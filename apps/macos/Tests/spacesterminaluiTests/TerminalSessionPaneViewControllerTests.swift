import Carbon
import XCTest
import spacesterminalcore

@testable import spacesterminalghostty
@testable import spacesterminalui

/// Test state provider that reads the same on-disk terminal session store the
/// daemon writes. Production injects a Device-API-backed model instead; this lets
/// existing tests keep seeding state through `TerminalSessionPersistence` while the
/// controller itself only ever reads through the injected provider.
@MainActor final class PersistenceBackedTerminalSessionStateProvider: TerminalSessionStateProviding {
    private let paths: TerminalSessionPaths
    /// Settable so a test can drive the pane's connection banner without a device: the on-disk store
    /// this reads has no notion of a subscription, and the production model owns the tracker.
    var connectionStageTracker: TerminalConnectionStageTracker
    private(set) var retryRequestCount = 0

    init(paths: TerminalSessionPaths, connectionStageTracker: TerminalConnectionStageTracker = TerminalConnectionStageTracker()) {
        self.paths = paths
        self.connectionStageTracker = connectionStageTracker
    }

    var currentLaunchConfiguration: TerminalSessionLaunchConfiguration? { try? TerminalSessionPersistence.readLaunchConfiguration(paths: paths) }
    var currentRuntimeState: TerminalSessionRuntimeState? { try? TerminalSessionPersistence.readRuntimeState(paths: paths) }
    var currentAttachmentSnapshot: TerminalSessionAttachmentSnapshot? { try? TerminalSessionPersistence.readAttachmentSnapshot(paths: paths) }
    var latestRemoteStatePayload: GhosttyRemoteSessionStatePayload? { try? TerminalSessionPersistence.readRemoteSessionState(paths: paths) }
    /// Derived from `connectionStageTracker` so the coarse bit and the finer stage/banner reads can
    /// never disagree, matching the production model.
    var isStateStreamDisconnected: Bool { connectionStageTracker.stage != .connected }
    func refreshState() {}
    func retryStateStreamConnection() { retryRequestCount += 1 }
    func startStateStream(
        onUpdate _: @escaping @MainActor (GhosttyRemoteSessionStatePayload) -> Void, onDisconnect _: @escaping @MainActor ((any Error)?) -> Void
    ) {}
}

/// Pure in-memory state provider used to verify the pane controller renders,
/// refreshes, focuses, checks ownership, attaches, detaches, and closes without any
/// `TerminalSessionPersistence` access.
@MainActor final class FakeTerminalSessionStateProvider: TerminalSessionStateProviding {
    var currentLaunchConfiguration: TerminalSessionLaunchConfiguration?
    var currentRuntimeState: TerminalSessionRuntimeState?
    var currentAttachmentSnapshot: TerminalSessionAttachmentSnapshot?
    var latestRemoteStatePayload: GhosttyRemoteSessionStatePayload?
    var connectionStageTracker = TerminalConnectionStageTracker()
    /// Derived from `connectionStageTracker` so the coarse bit and the finer stage/banner reads can
    /// never disagree, matching the production model.
    var isStateStreamDisconnected: Bool { connectionStageTracker.stage != .connected }
    private(set) var refreshStateCallCount = 0
    private(set) var startStateStreamCallCount = 0
    private(set) var retryStateStreamConnectionCallCount = 0

    init(
        launchConfiguration: TerminalSessionLaunchConfiguration? = nil, runtimeState: TerminalSessionRuntimeState? = nil,
        attachmentSnapshot: TerminalSessionAttachmentSnapshot? = nil, latestRemoteStatePayload: GhosttyRemoteSessionStatePayload? = nil
    ) {
        currentLaunchConfiguration = launchConfiguration
        currentRuntimeState = runtimeState
        currentAttachmentSnapshot = attachmentSnapshot
        self.latestRemoteStatePayload = latestRemoteStatePayload
    }

    func refreshState() { refreshStateCallCount += 1 }
    func retryStateStreamConnection() { retryStateStreamConnectionCallCount += 1 }
    func startStateStream(
        onUpdate _: @escaping @MainActor (GhosttyRemoteSessionStatePayload) -> Void, onDisconnect _: @escaping @MainActor ((any Error)?) -> Void
    ) { startStateStreamCallCount += 1 }
}

// Persistence-backed control closures for tests. Production injects Device API
// closures; these keep the persistence-seeded test setup working now that the
// controller requires them (it has no DB defaults).
func persistenceBackedAttachAction(_ paths: TerminalSessionPaths) -> @Sendable (TerminalClient, TerminalAttachmentMode) throws -> Void {
    { client, mode in
        // attachClient validates the canonical session id, so read it from the seeded
        // launch configuration rather than guessing from the path.
        let sessionID =
            (try? TerminalSessionPersistence.readLaunchConfiguration(paths: paths))?.sessionID ?? (paths.rootDirectory as NSString).lastPathComponent
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: ISO8601DateFormatter().string(from: Date()))
    }
}

func persistenceBackedDetachAction(_ paths: TerminalSessionPaths) -> @Sendable (String) throws -> Void {
    { clientID in try TerminalSessionPersistence.detachClient(id: clientID, paths: paths, detachedAt: ISO8601DateFormatter().string(from: Date())) }
}

final class TerminalSessionPaneViewControllerTests: XCTestCase {
    private var originalDatabasePath: String?
    private var originalRuntimeDirectory: String?
    private var databaseRoot: URL?

    override func setUpWithError() throws {
        try super.setUpWithError()
        originalDatabasePath = ProcessInfo.processInfo.environment["SPACES_DB_PATH"]
        originalRuntimeDirectory = ProcessInfo.processInfo.environment["SPACES_RUNTIME_DIR"]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        databaseRoot = root
        setenv("SPACES_DB_PATH", root.appendingPathComponent("spaces.db").path, 1)
        setenv("SPACES_RUNTIME_DIR", root.appendingPathComponent("runtime", isDirectory: true).path, 1)
    }

    override func tearDownWithError() throws {
        if let originalDatabasePath { setenv("SPACES_DB_PATH", originalDatabasePath, 1) } else { unsetenv("SPACES_DB_PATH") }
        if let originalRuntimeDirectory { setenv("SPACES_RUNTIME_DIR", originalRuntimeDirectory, 1) } else { unsetenv("SPACES_RUNTIME_DIR") }
        if let databaseRoot { try? FileManager.default.removeItem(at: databaseRoot) }
        databaseRoot = nil
        originalDatabasePath = nil
        originalRuntimeDirectory = nil
        try super.tearDownWithError()
    }

    @MainActor private final class FakeGhosttySessionHost: TerminalGhosttySessionHosting {
        var connectionStageTracker = TerminalConnectionStageTracker()
        var hasSurface = true
        var snapshotValue: GhosttyTerminalSnapshot?
        var snapshotTextValue: String?
        var sessionSnapshotTextValue: String?
        var debugVisibleSurfaceTextValue: String?
        var debugSurfaceSelectionTextValue: String?
        var effectiveTitle = "ghostty"
        var effectiveWorkingDirectory = "/tmp/work"
        var didReleaseSurface = false
        var copiedSelection = false
        var pastedClipboard = false
        var focusedStates: [(clientID: String, focused: Bool)] = []
        var focusWindowCount = 0
        var synchronizeSurfaceGeometryCount = 0
        var prepareRenderStateExportCount = 0
        var attachCount = 0
        var attachedModes: [TerminalAttachmentMode] = []
        var recordedBindingActions: [String] = []
        var handledKeySpecifiers: [String] = []
        var handleKeyEventCallCount = 0
        var searchDebugState = GhosttyTerminalSearchDebugState(isVisible: false, query: "", total: nil, selected: nil)
        var activeOwnerClientIDValue: String?
        var debugSurfaceRefreshRequestCount = 0
        var appliedTerminalTextSizes: [TerminalTextSize] = []
        func attach(client: TerminalClient, mode: TerminalAttachmentMode, into container: NSView?) throws {
            attachCount += 1
            attachedModes.append(mode)
            if mode == .owner { activeOwnerClientIDValue = client.id }
        }
        func releaseRendererSurface() { didReleaseSurface = true }
        func setFocused(_ focused: Bool, for clientID: String) { focusedStates.append((clientID, focused)) }
        func focusWindow(_ window: NSWindow?) { focusWindowCount += 1 }
        @discardableResult func handleKeyEvent(_ event: NSEvent, for clientID: String) -> Bool {
            _ = clientID
            handleKeyEventCallCount += 1
            guard let keySpec = GhosttyMirrorTerminalView.remoteKeySpecifier(for: event) else { return false }
            handledKeySpecifiers.append(keySpec)
            return true
        }
        @discardableResult func synchronizeSurfaceGeometry() -> Bool {
            synchronizeSurfaceGeometryCount += 1
            return true
        }
        func activeOwnerClientID() -> String? { activeOwnerClientIDValue }
        func hasRenderableSurface() -> Bool { hasSurface }
        func requestSurfaceRefresh() { debugSurfaceRefreshRequestCount += 1 }
        func prepareRenderStateExport() { prepareRenderStateExportCount += 1 }
        func snapshot() -> GhosttyTerminalSnapshot? { snapshotValue }
        func snapshotText() -> String? { snapshotTextValue }
        func sessionSnapshot() -> GhosttyTerminalSnapshot? { snapshotValue }
        func sessionSnapshotText() -> String? { sessionSnapshotTextValue ?? snapshotTextValue }
        func applyTerminalTextSize(_ size: TerminalTextSize) { appliedTerminalTextSizes.append(size) }
        var copySelectionCallCount = 0
        var selectAllCallCount = 0
        func copySelectionToPasteboard() {
            copiedSelection = true
            copySelectionCallCount += 1
        }
        func selectAll() { selectAllCallCount += 1 }
        func pasteClipboardContents() -> Bool {
            pastedClipboard = true
            return true
        }
        @discardableResult func sendTextAsPaste(_ text: String) -> Bool {
            pastedClipboard = !text.isEmpty
            return !text.isEmpty
        }
        @discardableResult func performBindingAction(_ action: String) -> Bool {
            recordedBindingActions.append(action)
            switch action {
            case "start_search": searchDebugState = .init(isVisible: true, query: searchDebugState.query, total: nil, selected: nil)
            case "end_search": searchDebugState = .init(isVisible: false, query: "", total: nil, selected: nil)
            case let queryAction where queryAction.hasPrefix("search:"):
                searchDebugState = .init(
                    isVisible: true, query: String(queryAction.dropFirst("search:".count)), total: searchDebugState.total,
                    selected: searchDebugState.selected)
            default: break
            }
            return true
        }
        @discardableResult func sendScroll(horizontal: CGFloat, vertical: CGFloat, scrollMods: Int32, pointerPosition: TerminalScrollPointerPosition?)
            -> Bool
        {
            _ = scrollMods
            _ = pointerPosition
            debugSurfaceRefreshRequestCount += 1
            return true
        }
        @discardableResult func clearScreenAndScrollback() -> Bool {
            debugSurfaceRefreshRequestCount += 1
            return true
        }
        var debugSearchState: GhosttyTerminalSearchDebugState { searchDebugState }
        func debugVisibleSurfaceText() -> String? { debugVisibleSurfaceTextValue ?? snapshotTextValue }
        func debugSurfaceSelectionText() -> String? { debugSurfaceSelectionTextValue }
    }

    private final class ClientCapture: @unchecked Sendable {
        var attachedClientID: String?
        var attachedMode: TerminalAttachmentMode?
        var attachedModes: [TerminalAttachmentMode] = []
        var detachedClientID: String?
        /// The detached client id observed at the moment the close hook ran, used to prove the hook
        /// fires only after the async detach has landed.
        var detachedClientIDWhenCloseHookRan: String?
        var closeHookRan = false
        /// Whether the close hook reported the pane as the session's owner, or its session as ended.
        var closeHookOwnedOrEnded: Bool?
    }

    /// Records the pane's attach/detach sends in the order they reach the daemon, and can hold the
    /// first of them open. The pane issues both off the main actor, so a gate is what lets a test
    /// observe what the pane did while a send was still outstanding — the slow-link case the async
    /// attach exists for.
    private final class GatedControlSendRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var events: [String] = []
        /// Bounded so a regression that makes a send synchronous fails an assertion instead of
        /// hanging the suite.
        private let gateTimeoutSeconds = 5.0

        func recordAfterGate(_ event: String) {
            _ = gate.wait(timeout: .now() + gateTimeoutSeconds)
            record(event)
        }

        /// Records that a send started and then holds it open. Where `recordAfterGate` proves a send has
        /// not happened, this proves one is in flight: the entry is the test's signal that the send is
        /// past the pane's current-intent check and blocked inside the action, which is the only window
        /// in which an outstanding send can still be superseded.
        func recordThenAwaitGate(_ event: String) {
            record(event)
            _ = gate.wait(timeout: .now() + gateTimeoutSeconds)
        }

        func record(_ event: String) {
            lock.lock()
            events.append(event)
            lock.unlock()
        }

        func openGate() { gate.signal() }

        var recorded: [String] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }
    }

    private final class TakeoverAttemptRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var attemptClientIDs: [String] = []

        func record(clientID: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            attemptClientIDs.append(clientID)
            return attemptClientIDs.count
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return attemptClientIDs.count
        }
    }

    private final class ValidatedItem: NSObject, NSValidatedUserInterfaceItem {
        let action: Selector?

        init(action: Selector?) { self.action = action }

        var tag: Int { 0 }
    }

    @MainActor private func ghosttySnapshot(text: String = "hi") -> GhosttyTerminalSnapshot {
        let cells = text.unicodeScalars.map {
            GhosttyTerminalSnapshot.Cell(codepoint: $0.value, foregroundRGB: 0xFFFFFF, backgroundRGB: 0x000000, flags: 0)
        }
        return GhosttyTerminalSnapshot(
            columns: max(text.count, 1), rows: 1, cursorColumn: max(text.count - 1, 0), cursorRow: 0, cursorVisible: true,
            defaultForegroundRGB: 0xFFFFFF, defaultBackgroundRGB: 0x000000, cells: cells)
    }

    private func normalizedRenderedOutput(_ text: String) -> String {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").split(
            separator: "\n", omittingEmptySubsequences: false
        ).map { line in String(line).replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    @MainActor private func keyEvent(
        keyCode: Int, characters: String, modifiers: NSEvent.ModifierFlags = .command, charactersIgnoringModifiers: String? = nil
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil, characters: characters,
                charactersIgnoringModifiers: charactersIgnoringModifiers ?? characters.lowercased(), isARepeat: false, keyCode: UInt16(keyCode)))
    }

    /// Hosts the pane's view in a real window the way the app's pane container does.
    /// Used by tests that exercise first-responder routing or need a resolved layout
    /// pass; the pane itself never creates or owns a window.
    @MainActor private func makeHostWindow(for controller: TerminalSessionPaneViewController) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 880, height: 600))
        window.contentView = container
        container.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: container.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        window.layoutIfNeeded()
        return window
    }

    private func imageData(type: NSBitmapImageRep.FileType = .png, width: Int = 2, height: Int = 2) throws -> Data {
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32))
        for x in 0..<width {
            for y in 0..<height {
                bitmap.setColor(NSColor(calibratedRed: CGFloat(x + 1) / CGFloat(width + 1), green: 0.25, blue: 0.75, alpha: 1), atX: x, y: y)
            }
        }
        return try XCTUnwrap(bitmap.representation(using: type, properties: [:]))
    }

    private func srgbComponents(_ cgColor: CGColor) throws -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let resolved = try XCTUnwrap(NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB))
        return (resolved.redComponent, resolved.greenComponent, resolved.blueComponent, resolved.alphaComponent)
    }

    private func colorsApproximatelyMatch(_ lhs: CGColor, _ rhs: CGColor, tolerance: CGFloat = 0.01) -> Bool {
        guard let a = try? srgbComponents(lhs), let b = try? srgbComponents(rhs) else { return false }
        return abs(a.r - b.r) < tolerance && abs(a.g - b.g) < tolerance && abs(a.b - b.b) < tolerance && abs(a.a - b.a) < tolerance
    }

    private func assertColorsMatch(_ lhs: CGColor, _ rhs: CGColor, file: StaticString = #filePath, line: UInt = #line) throws {
        let a = try srgbComponents(lhs)
        let b = try srgbComponents(rhs)
        XCTAssertEqual(a.r, b.r, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(a.g, b.g, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(a.b, b.b, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(a.a, b.a, accuracy: 0.01, file: file, line: line)
    }

    @MainActor private func makeGhosttyController(
        sessionID: String, paths: TerminalSessionPaths, preferredAttachmentMode: TerminalAttachmentMode = .owner, host: FakeGhosttySessionHost? = nil,
        performInitialRefresh: Bool = true, reusableOwnerClientID: String? = nil,
        attachClientAction: (@Sendable (TerminalClient, TerminalAttachmentMode) throws -> Void)? = nil,
        takeoverAction: (@Sendable (String) throws -> TerminalControlResponse)? = nil, detachClientAction: (@Sendable (String) throws -> Void)? = nil,
        pasteClipboardAction: (@MainActor () -> Bool)? = nil,
        pasteImageAction: (@MainActor (TerminalPasteboardImage) async throws -> TerminalControlResponse)? = nil,
        pasteboardImageReadAction: (@MainActor () -> TerminalPasteboardImageReadResult)? = nil,
        ownerWindowFocusAction: (@MainActor (NSWindow?) -> Void)? = nil, ownerSurfaceFocusAction: (@MainActor (Bool) -> Void)? = nil,
        onWindowClose: (@MainActor (String, String, Bool) -> Void)? = nil,
        connectionStageTracker: TerminalConnectionStageTracker = TerminalConnectionStageTracker(),
        sessionHostProvider: (@MainActor @Sendable (TerminalSessionLaunchConfiguration, TerminalSessionPaths) -> any TerminalGhosttySessionHosting)? =
            nil
    ) -> TerminalSessionPaneViewController {
        let resolvedHost =
            host
            ?? {
                let host = FakeGhosttySessionHost()
                if preferredAttachmentMode == .owner { host.snapshotValue = ghosttySnapshot() } else { host.hasSurface = false }
                return host
            }()
        return TerminalSessionPaneViewController(
            sessionID: sessionID, paths: paths,
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths, connectionStageTracker: connectionStageTracker),
            preferredAttachmentMode: preferredAttachmentMode, performInitialRefresh: performInitialRefresh,
            reusableOwnerClientID: reusableOwnerClientID, pasteImageAction: pasteImageAction, pasteboardImageReadAction: pasteboardImageReadAction,
            takeoverAction: takeoverAction, attachClientAction: attachClientAction ?? persistenceBackedAttachAction(paths),
            detachClientAction: detachClientAction ?? persistenceBackedDetachAction(paths), defersInitialOwnerClientAttach: attachClientAction == nil,
            pasteClipboardAction: pasteClipboardAction, ownerWindowFocusAction: ownerWindowFocusAction,
            ownerSurfaceFocusAction: ownerSurfaceFocusAction, onWindowClose: onWindowClose,
            sessionHostProvider: sessionHostProvider ?? { @MainActor @Sendable _, _ in resolvedHost })
    }

    @MainActor func testControllerInitializesContentAndDefaultDisplayTitle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-1", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: persistenceBackedAttachAction(.init(rootDirectory: root.path)),
            detachClientAction: persistenceBackedDetachAction(.init(rootDirectory: root.path)))

        XCTAssertFalse(controller.view.subviews.isEmpty)
        XCTAssertEqual(controller.displayTitle, "Terminal session-1")
    }

    @MainActor func testShowAttachesClientAndCloseDetachesClient() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = ClientCapture()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-1", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { client, mode in
                capture.attachedClientID = client.id
                XCTAssertEqual(mode, .owner)
            }, detachClientAction: { clientID in capture.detachedClientID = clientID })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertNotNil(capture.attachedClientID)
        XCTAssertNil(capture.detachedClientID)

        controller.closeEmbedded()
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(capture.detachedClientID, capture.attachedClientID)
    }

    /// The pane controller renders, refreshes, attaches, and detaches purely from
    /// the injected state provider and control closures — it never reads the daemon's
    /// `spaces.db`. The store is left empty so any persistence read would surface as a
    /// nil runtime state, which the assertions reject.
    @MainActor func testControllerRendersFromInjectedProviderWithoutPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = TerminalSessionPaths(rootDirectory: root.path)

        let launchConfiguration = TerminalSessionLaunchConfiguration(
            sessionID: "session-provider", backend: .ghosttyEmbedded, title: "provider-title", workingDirectory: "/tmp/provider", shell: "/bin/zsh",
            command: nil, createdAt: "2026-06-29T00:00:00Z", workspaceID: "workspace-1", kind: .shell)
        let runtimeState = TerminalSessionRuntimeState(
            sessionID: "session-provider", backend: .ghosttyEmbedded, servicePID: 7, childPID: 8, state: .running, updatedAt: "2026-06-29T00:00:01Z",
            title: "provider-title", workingDirectory: "/tmp/provider", columns: 80, rows: 24)
        let provider = FakeTerminalSessionStateProvider(
            launchConfiguration: launchConfiguration, runtimeState: runtimeState, attachmentSnapshot: TerminalSessionAttachmentSnapshot())
        let capture = ClientCapture()
        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-provider", paths: paths, stateProvider: provider, preferredAttachmentMode: .owner, performInitialRefresh: false,
            attachClientAction: { client, mode in
                capture.attachedClientID = client.id
                capture.attachedMode = mode
            }, detachClientAction: { clientID in capture.detachedClientID = clientID }, sessionHostProvider: { _, _ in host })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        XCTAssertGreaterThan(provider.refreshStateCallCount, 0)
        XCTAssertEqual(controller.lastObservedRuntimeState?.state, .running)
        XCTAssertNotNil(capture.attachedClientID)
        XCTAssertEqual(capture.attachedMode, .owner)
        XCTAssertNil(try? TerminalSessionPersistence.readRuntimeState(paths: paths))

        controller.closeEmbedded()
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(capture.detachedClientID, capture.attachedClientID)
    }

    /// Re-showing the pane the user is already focused in and owns costs nothing on the wire: the
    /// refocus path moves keyboard focus and stops there, so repeat visits issue no state fetch and no
    /// re-attach however many times they happen. The full show path — what every pane that is not already
    /// owner-attached still runs — pays both.
    @MainActor func testRefocusingAnOwnerAttachedPaneIssuesNoStateFetchOrAttach() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let launchConfiguration = TerminalSessionLaunchConfiguration(
            sessionID: "session-refocus", backend: .ghosttyEmbedded, title: "refocus", workingDirectory: "/tmp/refocus", shell: "/bin/zsh",
            command: nil, createdAt: "2026-07-26T00:00:00Z", workspaceID: "workspace-1", kind: .shell)
        let runtimeState = TerminalSessionRuntimeState(
            sessionID: "session-refocus", backend: .ghosttyEmbedded, servicePID: 7, childPID: 8, state: .running, updatedAt: "2026-07-26T00:00:01Z",
            title: "refocus", workingDirectory: "/tmp/refocus", columns: 80, rows: 24)
        let provider = FakeTerminalSessionStateProvider(
            launchConfiguration: launchConfiguration, runtimeState: runtimeState, attachmentSnapshot: TerminalSessionAttachmentSnapshot())
        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-refocus", paths: .init(rootDirectory: root.path), stateProvider: provider, preferredAttachmentMode: .owner,
            performInitialRefresh: false, attachClientAction: { _, _ in }, detachClientAction: { _ in }, sessionHostProvider: { _, _ in host })

        controller.showEmbedded(focus: true)
        // The pane holds the owner surface once the attach it issued has landed: until then it is not
        // the daemon's owner, so the host is held at viewer.
        await controller.debugAwaitPendingClientControl()
        XCTAssertTrue(controller.holdsOwnerAttachedSurface)

        let refreshStateCallCount = provider.refreshStateCallCount
        let attachCount = host.attachCount
        for _ in 0..<5 { controller.focusEmbeddedTerminalInput() }

        XCTAssertEqual(provider.refreshStateCallCount, refreshStateCallCount)
        XCTAssertEqual(host.attachCount, attachCount)

        controller.showEmbedded(focus: true)

        XCTAssertGreaterThan(provider.refreshStateCallCount, refreshStateCallCount)
        XCTAssertGreaterThan(host.attachCount, attachCount)
    }

    /// A pane whose session another client has taken over does not hold the owner attachment, so a
    /// re-show of it must not be short-circuited: reclaiming ownership is the point of the request.
    @MainActor func testPaneWhoseSessionAnotherClientOwnsDoesNotHoldTheOwnerSurface() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let launchConfiguration = TerminalSessionLaunchConfiguration(
            sessionID: "session-owner-moved", backend: .ghosttyEmbedded, title: "moved", workingDirectory: "/tmp/moved", shell: "/bin/zsh",
            command: nil, createdAt: "2026-07-26T00:00:00Z", workspaceID: "workspace-1", kind: .shell)
        let runtimeState = TerminalSessionRuntimeState(
            sessionID: "session-owner-moved", backend: .ghosttyEmbedded, servicePID: 7, childPID: 8, state: .running,
            updatedAt: "2026-07-26T00:00:01Z", title: "moved", workingDirectory: "/tmp/moved", columns: 80, rows: 24)
        let provider = FakeTerminalSessionStateProvider(
            launchConfiguration: launchConfiguration, runtimeState: runtimeState, attachmentSnapshot: TerminalSessionAttachmentSnapshot())
        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-owner-moved", paths: .init(rootDirectory: root.path), stateProvider: provider, preferredAttachmentMode: .owner,
            performInitialRefresh: false, attachClientAction: { _, _ in }, detachClientAction: { _ in }, sessionHostProvider: { _, _ in host })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertTrue(controller.holdsOwnerAttachedSurface)

        host.activeOwnerClientIDValue = "iphone-client"

        XCTAssertFalse(controller.holdsOwnerAttachedSurface)
    }

    /// `AppKitController.openTerminalSessionPane`'s refocus shortcut calls `requestOwnershipIfNeeded()`
    /// on every owner-mode `spaces terminal show`, but only takes that shortcut when the pane already
    /// holds the owner surface. A warm reclaim in that state must stay a pure focus operation: reattaching
    /// to the host and refreshing on every such call would defeat `canRefocusTerminalPaneWithoutReattaching`'s
    /// whole purpose.
    @MainActor func testAWarmConfirmedOwnerReclaimIsANoOpSoTheRefocusShortcutStaysReattachFree() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-warm-owner"
        // Pin this pane's own client id so the seeded attachment snapshot below can name it directly,
        // rather than racing whatever id the controller would otherwise mint for itself.
        let ownClientID = "warm-owner-client"
        let launchConfiguration = TerminalSessionLaunchConfiguration(
            sessionID: sessionID, backend: .ghosttyEmbedded, title: "warm", workingDirectory: "/tmp/warm", shell: "/bin/zsh", command: nil,
            createdAt: "2026-07-26T00:00:00Z", workspaceID: "workspace-1", kind: .shell)
        let runtimeState = TerminalSessionRuntimeState(
            sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 7, childPID: 8, state: .running, updatedAt: "2026-07-26T00:00:01Z",
            title: "warm", workingDirectory: "/tmp/warm", columns: 80, rows: 24)
        // The warm no-op guard lives inside the snapshot-confirmed-owner branch of
        // `requestOwnershipIfNeeded`, which only triggers when the attachment snapshot itself already
        // names this client as the active, non-detached owner (not just the host-local state) — the
        // actual shape of the production warm state the refocus shortcut hits.
        let ownerAttachment = TerminalAttachment(sessionID: sessionID, clientID: ownClientID, mode: .owner, attachedAt: "2026-07-26T00:00:00Z")
        let provider = FakeTerminalSessionStateProvider(
            launchConfiguration: launchConfiguration, runtimeState: runtimeState,
            attachmentSnapshot: TerminalSessionAttachmentSnapshot(clients: [], attachments: [ownerAttachment]))
        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot()
        let controller = TerminalSessionPaneViewController(
            sessionID: sessionID, paths: .init(rootDirectory: root.path), stateProvider: provider, preferredAttachmentMode: .owner,
            performInitialRefresh: false, reusableOwnerClientID: ownClientID, attachClientAction: { _, _ in }, detachClientAction: { _ in },
            sessionHostProvider: { _, _ in host })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertTrue(controller.holdsOwnerAttachedSurface, "precondition: the pane already holds the owner surface")
        XCTAssertEqual(controller.clientAttachmentLifecycle, .attached(mode: .owner), "precondition: the attach already confirmed")

        let refreshCountBeforeReclaim = controller.debugRefreshNowCallCountForTesting
        controller.requestOwnershipIfNeeded()

        XCTAssertEqual(
            controller.debugRefreshNowCallCountForTesting, refreshCountBeforeReclaim,
            "a warm reclaim while already the confirmed owner must not trigger a presentation refresh")
        XCTAssertEqual(
            controller.clientAttachmentLifecycle, .attached(mode: .owner), "a warm reclaim must not perturb an already-confirmed attachment")
    }

    @MainActor func testCloseForSessionTerminationSkipsDetachAndSurfaceRelease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = ClientCapture()
        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        let controller = makeGhosttyController(
            sessionID: "session-termination", paths: .init(rootDirectory: root.path), host: host,
            attachClientAction: { client, _ in capture.attachedClientID = client.id },
            detachClientAction: { clientID in capture.detachedClientID = clientID })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertNotNil(capture.attachedClientID)

        controller.closeEmbedded(sessionIsTerminating: true)

        // Draining proves the negative: a detach queued by this close would have run by now.
        await controller.debugAwaitPendingClientControl()
        XCTAssertNil(capture.detachedClientID)
        XCTAssertFalse(host.didReleaseSurface)
        XCTAssertTrue(controller.debugDidCloseWindow)
    }

    @MainActor func testCloseEmbeddedDetachesClientAsynchronously() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = ClientCapture()
        let detachedExpectation = expectation(description: "detach client asynchronously")
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-async-detach", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { client, mode in
                capture.attachedClientID = client.id
                XCTAssertEqual(mode, .owner)
            },
            detachClientAction: { clientID in
                capture.detachedClientID = clientID
                detachedExpectation.fulfill()
            })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertNotNil(capture.attachedClientID)

        controller.closeEmbedded()

        await fulfillment(of: [detachedExpectation], timeout: 1)
        XCTAssertEqual(capture.detachedClientID, capture.attachedClientID)
    }

    /// The close hook must run only after the async detach has landed, so the owner's ad hoc cleanup
    /// reads an attachment snapshot that already reflects this client leaving. Asserting the detach was
    /// captured by the time the hook fires guards against the pane leaking a shell on close.
    @MainActor func testCloseEmbeddedRunsCloseHookAfterAsyncDetach() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = ClientCapture()
        let hookRan = expectation(description: "close hook runs")
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-close-hook", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { client, _ in capture.attachedClientID = client.id },
            detachClientAction: { clientID in capture.detachedClientID = clientID },
            onCloseClientDetached: { _ in
                capture.detachedClientIDWhenCloseHookRan = capture.detachedClientID
                hookRan.fulfill()
            })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertNotNil(capture.attachedClientID)

        controller.closeEmbedded()

        await fulfillment(of: [hookRan], timeout: 1)
        XCTAssertEqual(capture.detachedClientIDWhenCloseHookRan, capture.attachedClientID)
    }

    /// Presenting a pane must not wait on the attach: the attach is a device round-trip that takes
    /// seconds on a slow link, and a workspace switch presents every pane in it from the main thread.
    /// The show completes against the pane's last known state while the attach is still outstanding,
    /// and the attach still reaches the daemon exactly once, in the mode the show asked for.
    @MainActor func testShowEmbeddedCompletesWithoutWaitingForTheAttachSend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = GatedControlSendRecorder()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-async-attach", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { _, mode in recorder.recordAfterGate("attach:\(mode.rawValue)") },
            detachClientAction: { _ in recorder.record("detach") })

        controller.showEmbedded(focus: true)

        XCTAssertTrue(recorder.recorded.isEmpty, "showEmbedded returned only after the attach send landed")

        recorder.openGate()
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(recorder.recorded, ["attach:\(TerminalAttachmentMode.owner.rawValue)"])
    }

    /// A close during an outstanding attach drops that attach instead of sending it: the close
    /// supersedes the attachment the pane was asking for, so the attach never reaches the daemon and
    /// there is no attachment for the detach behind it to have to take back down. The detach still
    /// goes — it is what releases an attachment this pane may already hold from an earlier show.
    @MainActor func testCloseDuringOutstandingAttachDropsTheSupersededAttach() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = GatedControlSendRecorder()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-attach-detach-order", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { _, mode in recorder.record("attach:\(mode.rawValue)") }, detachClientAction: { _ in recorder.record("detach") })

        controller.showEmbedded(focus: true)
        // The attachment intent is recorded before the send, so this is the pane with an attach
        // outstanding — the state the close has to supersede.
        XCTAssertTrue(controller.isClientAttached)

        controller.closeEmbedded()

        XCTAssertTrue(recorder.recorded.isEmpty)

        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(recorder.recorded, ["detach"])
        XCTAssertFalse(controller.isClientAttached)
    }

    /// Ordering the sends is not enough on its own: a queued attach whose intent the pane has already
    /// replaced must never reach the daemon. Here another client takes the session while this pane's
    /// owner attach is still queued, so the refresh replaces it with a viewer attach. Sending the stale
    /// owner attach anyway would displace the new owner and the viewer attach behind it would then
    /// demote this client, leaving the session with nobody owning it.
    @MainActor func testAttachSupersededBeforeItSendsNeverReachesTheDaemon() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-superseded-owner-attach"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "superseded", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let recorder = GatedControlSendRecorder()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost, attachClientAction: { _, mode in recorder.record("attach:\(mode.rawValue)") },
            detachClientAction: { _ in recorder.record("detach") })

        // Nothing owns the session yet, so the show asks for owner.
        controller.showEmbedded(focus: true)
        XCTAssertEqual(controller.attachmentMode, .owner)

        // Another client takes ownership before that attach is sent; the refresh that sees it replaces
        // the pane's intent with a viewer attach.
        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:00:02Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:02Z")
        controller.debugForceRefresh()

        XCTAssertTrue(recorder.recorded.isEmpty)

        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(recorder.recorded, ["attach:\(TerminalAttachmentMode.viewer.rawValue)"])
        XCTAssertEqual(controller.attachmentMode, .viewer)
    }

    /// A failed attach is the one case the optimistic attachment state is wrong: the pane says why in
    /// the input status and forgets the attachment, so presenting it again attaches instead of
    /// treating the failed request as the live one.
    @MainActor func testFailedAttachSurfacesTheErrorAndRetriesOnNextShow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        enum AttachFailure: Error { case deviceUnreachable }
        let recorder = GatedControlSendRecorder()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-attach-failure", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { _, mode in
                recorder.record("attach:\(mode.rawValue)")
                throw AttachFailure.deviceUnreachable
            }, detachClientAction: { _ in recorder.record("detach") })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        XCTAssertTrue(controller.debugInputStatus.contains("deviceUnreachable"), controller.debugInputStatus)
        XCTAssertTrue(controller.debugShowsInputStatus)
        XCTAssertFalse(controller.isClientAttached)

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(recorder.recorded, ["attach:\(TerminalAttachmentMode.owner.rawValue)", "attach:\(TerminalAttachmentMode.owner.rawValue)"])
    }

    /// An attach the daemon has answered clears the failure an earlier attempt left behind: a pane that
    /// is attached and healthy must not keep showing why a previous try did not land.
    @MainActor func testSuccessfulAttachClearsTheEarlierAttachFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        enum AttachFailure: Error { case deviceUnreachable }
        let recorder = GatedControlSendRecorder()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-attach-failure-cleared", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { _, mode in
                recorder.record("attach:\(mode.rawValue)")
                if recorder.recorded.count == 1 { throw AttachFailure.deviceUnreachable }
            }, detachClientAction: { _ in recorder.record("detach") })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertTrue(controller.debugInputStatus.contains("deviceUnreachable"), controller.debugInputStatus)

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(controller.debugInputStatus, "")
        XCTAssertFalse(controller.debugShowsInputStatus)
        XCTAssertTrue(controller.isClientAttached)
    }

    /// An attach superseded while it was already in flight — the one window the pre-send check cannot
    /// cover — must not report its failure: the pane has moved on to a newer attach, and reporting it
    /// would leave an attached, healthy pane showing an obsolete error that nothing later takes down.
    @MainActor func testSupersededAttachFailureLeavesNoErrorOnTheNewerAttach() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        enum AttachFailure: Error { case deviceUnreachable }
        let recorder = GatedControlSendRecorder()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-superseded-attach", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { _, mode in
                // The first send is held open mid-flight so the ownership request below supersedes it
                // there; it then fails, which is the case under test.
                guard recorder.recorded.isEmpty else {
                    recorder.record("attach:\(mode.rawValue)")
                    return
                }
                recorder.recordThenAwaitGate("attach:\(mode.rawValue)")
                throw AttachFailure.deviceUnreachable
            }, detachClientAction: { _ in recorder.record("detach") })

        controller.showEmbedded(focus: true)
        // Yields the main actor so the queued send passes its current-intent check and reaches the
        // action, which is where it parks until the gate opens.
        let inFlightDeadline = Date().addingTimeInterval(5)
        while recorder.recorded.isEmpty && Date() < inFlightDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(recorder.recorded.count, 1)

        controller.requestOwnershipIfNeeded()

        recorder.openGate()
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(recorder.recorded, ["attach:\(TerminalAttachmentMode.owner.rawValue)", "attach:\(TerminalAttachmentMode.owner.rawValue)"])
        XCTAssertEqual(controller.debugInputStatus, "")
        XCTAssertFalse(controller.debugShowsInputStatus)
        XCTAssertTrue(controller.isClientAttached)
    }

    /// The close hook reports ownership so the host asks the daemon to stop an ad hoc terminal only for an
    /// owner close. An owner pane reports true.
    @MainActor func testCloseHookReportsOwnershipForOwnerPane() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = ClientCapture()
        let hookRan = expectation(description: "close hook runs")
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-owner-close", paths: .init(rootDirectory: root.path),
            stateProvider: Self.ownedSessionStateProvider(sessionID: "session-owner-close", ownerClientID: "pane-owner"),
            reusableOwnerClientID: "pane-owner", attachClientAction: { client, _ in capture.attachedClientID = client.id },
            detachClientAction: { clientID in capture.detachedClientID = clientID },
            onCloseClientDetached: { ownedOrEnded in
                capture.closeHookOwnedOrEnded = ownedOrEnded
                hookRan.fulfill()
            })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        controller.closeEmbedded()

        await fulfillment(of: [hookRan], timeout: 1)
        XCTAssertEqual(capture.closeHookOwnedOrEnded, true)
    }

    /// A viewer close must never stop the session, so the hook reports no ownership even though the pane
    /// is closing the same way an owner would.
    @MainActor func testCloseHookReportsNoOwnershipForViewerPane() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = ClientCapture()
        let hookRan = expectation(description: "close hook runs")
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-viewer-close", paths: .init(rootDirectory: root.path),
            stateProvider: Self.ownedSessionStateProvider(sessionID: "session-viewer-close", ownerClientID: "another-device"),
            preferredAttachmentMode: .viewer, attachClientAction: { client, _ in capture.attachedClientID = client.id },
            detachClientAction: { clientID in capture.detachedClientID = clientID },
            onCloseClientDetached: { ownedOrEnded in
                capture.closeHookOwnedOrEnded = ownedOrEnded
                hookRan.fulfill()
            })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        controller.closeEmbedded()

        await fulfillment(of: [hookRan], timeout: 1)
        XCTAssertEqual(capture.closeHookOwnedOrEnded, false)
    }

    /// An ended session's pane holds no attachment to have owned, so ownership alone would silence the
    /// close hook and leave the dead terminal's row behind. Closing it is the user dismissing it, and the
    /// hook has to report that.
    @MainActor func testCloseHookReportsRequestForEndedSessionPane() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = ClientCapture()
        let hookRan = expectation(description: "close hook runs")
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-ended-close", paths: .init(rootDirectory: root.path),
            stateProvider: Self.endedSessionStateProvider(sessionID: "session-ended-close"),
            attachClientAction: { client, _ in capture.attachedClientID = client.id },
            detachClientAction: { clientID in capture.detachedClientID = clientID },
            onCloseClientDetached: { ownedOrEnded in
                capture.closeHookOwnedOrEnded = ownedOrEnded
                hookRan.fulfill()
            })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        controller.closeEmbedded()

        await fulfillment(of: [hookRan], timeout: 1)
        XCTAssertEqual(capture.closeHookOwnedOrEnded, true)
    }

    /// A session that has exited, with no attachments left on it.
    @MainActor private static func endedSessionStateProvider(sessionID: String) -> FakeTerminalSessionStateProvider {
        FakeTerminalSessionStateProvider(
            launchConfiguration: TerminalSessionLaunchConfiguration(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "shell", workingDirectory: "/tmp", shell: "/bin/zsh", command: nil,
                createdAt: "2026-08-01T00:00:00Z", workspaceID: "workspace-1", kind: .shell),
            runtimeState: TerminalSessionRuntimeState(
                sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 7, childPID: 8, state: .exited, updatedAt: "2026-08-01T00:00:02Z",
                title: "shell", workingDirectory: "/tmp", columns: 80, rows: 24), attachmentSnapshot: TerminalSessionAttachmentSnapshot())
    }

    /// A live session whose owner attachment belongs to `ownerClientID`.
    @MainActor private static func ownedSessionStateProvider(sessionID: String, ownerClientID: String) -> FakeTerminalSessionStateProvider {
        FakeTerminalSessionStateProvider(
            launchConfiguration: TerminalSessionLaunchConfiguration(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "shell", workingDirectory: "/tmp", shell: "/bin/zsh", command: nil,
                createdAt: "2026-08-01T00:00:00Z", workspaceID: "workspace-1", kind: .shell),
            runtimeState: TerminalSessionRuntimeState(
                sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 7, childPID: 8, state: .running, updatedAt: "2026-08-01T00:00:01Z",
                title: "shell", workingDirectory: "/tmp", columns: 80, rows: 24),
            attachmentSnapshot: TerminalSessionAttachmentSnapshot(
                clients: [TerminalClient(id: ownerClientID, kind: .local, identity: TerminalClientIdentity(label: "owner"), connectedAt: "now")],
                attachments: [TerminalAttachment(sessionID: sessionID, clientID: ownerClientID, mode: .owner, attachedAt: "now")]))
    }

    /// A session-terminating close is the daemon already stopping the session, so it must not fire the
    /// close hook — running the ad hoc cleanup then would be redundant work against a dying session.
    @MainActor func testCloseForSessionTerminationSkipsCloseHook() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = ClientCapture()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-terminate-no-hook", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { client, _ in capture.attachedClientID = client.id },
            detachClientAction: { clientID in capture.detachedClientID = clientID }, onCloseClientDetached: { _ in capture.closeHookRan = true })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertNotNil(capture.attachedClientID)

        controller.closeEmbedded(sessionIsTerminating: true)

        // Draining proves the negative: a detach queued by this close would have run by now.
        await controller.debugAwaitPendingClientControl()
        XCTAssertNil(capture.detachedClientID)
        XCTAssertFalse(capture.closeHookRan)
    }

    @MainActor func testViewerShowAttachesClientAsViewer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let expectation = expectation(description: "attach viewer client")
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-1", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)), preferredAttachmentMode: .viewer,
            attachClientAction: { _, mode in
                XCTAssertEqual(mode, .viewer)
                expectation.fulfill()
            }, detachClientAction: persistenceBackedDetachAction(.init(rootDirectory: root.path)))

        controller.showEmbedded(focus: true)
        wait(for: [expectation], timeout: 1)
    }

    @MainActor func testViewerUsesConfiguredSessionHostProviderWithoutAttachingLiveSurface() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-viewer-provider"
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let launchConfiguration = TerminalSessionLaunchConfiguration(
            sessionID: sessionID, title: "viewer-provider", workingDirectory: "/tmp/viewer-provider", shell: "/bin/zsh", command: nil,
            createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell)
        try TerminalSessionPersistence.writeLaunchConfiguration(launchConfiguration, paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: sessionID, servicePID: 1, childPID: nil, state: .running, updatedAt: "2026-05-20T00:00:00Z",
                title: launchConfiguration.title, workingDirectory: launchConfiguration.workingDirectory, columns: 80, rows: 24), paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "viewer")
        var providerCallCount = 0
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, preferredAttachmentMode: .viewer, host: host, performInitialRefresh: false,
            sessionHostProvider: { _, _ in
                providerCallCount += 1
                return host
            })

        controller.showEmbedded(focus: true)

        XCTAssertEqual(providerCallCount, 1)
        XCTAssertEqual(host.attachCount, 0)
        XCTAssertTrue(host.attachedModes.isEmpty)
    }

    @MainActor func testRuntimeNotificationDuringHostCreationDoesNotReenterHostResolution() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-host-notification-reentry"
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "reentry", workingDirectory: "/tmp/reentry", shell: "/bin/zsh", command: nil,
                createdAt: "2026-06-06T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: nil, state: .exited, updatedAt: "2026-06-06T00:00:01Z"),
            paths: paths)
        let host = FakeGhosttySessionHost()
        host.hasSurface = false
        var providerCallCount = 0

        _ = makeGhosttyController(
            sessionID: sessionID, paths: paths, preferredAttachmentMode: .viewer,
            sessionHostProvider: { _, _ in
                providerCallCount += 1
                TerminalSessionNotification.post(.spacesTerminalRuntimeStateDidChange, sessionID: sessionID)
                return host
            })
        await Task.yield()

        XCTAssertEqual(providerCallCount, 1)
    }

    @MainActor func testRuntimeNotificationDuringOwnerHostCreationDoesNotReenterAttachResolution() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-owner-host-notification-reentry"
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "owner-reentry", workingDirectory: "/tmp/reentry", shell: "/bin/zsh",
                command: nil, createdAt: "2026-06-06T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 2, state: .running, updatedAt: "2026-06-06T00:00:01Z"),
            paths: paths)
        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        var providerCallCount = 0
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, preferredAttachmentMode: .owner, performInitialRefresh: false,
            sessionHostProvider: { _, _ in
                providerCallCount += 1
                TerminalSessionNotification.post(.spacesTerminalRuntimeStateDidChange, sessionID: sessionID)
                return host
            })
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window"), connectedAt: "2026-06-06T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: owner, mode: .owner, paths: paths, attachedAt: "2026-06-06T00:00:00Z")

        controller.debugForceRefresh()

        XCTAssertEqual(providerCallCount, 1)
        XCTAssertEqual(host.attachCount, 1)
        XCTAssertEqual(host.attachedModes, [.owner])
    }

    @MainActor func testDefaultGhosttyOwnerDoesNotRenderOutputLogWhenLiveStreamIsUnavailable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-1", title: "session title", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: "session-1", servicePID: 1, childPID: 2, state: .running, updatedAt: "2026-05-09T00:00:01Z"), paths: paths)
        try "echo hello\necho hello\n".write(toFile: paths.outputPath, atomically: true, encoding: .utf8)

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-1", paths: paths, stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths),
            attachClientAction: persistenceBackedAttachAction(paths), detachClientAction: persistenceBackedDetachAction(paths))

        XCTAssertEqual(controller.displayTitle, "session title")
        // An interactive session this pane owns resolves to `.ghosttyOwner` whether or not a frame has
        // landed yet (see `resolveVisibleRenderer`'s doc comment) — the output-log text view is never the
        // fallback for a missing first frame, so nothing here can leak the on-disk output log.
        XCTAssertTrue(controller.debugShowsTerminalSurface)
        XCTAssertFalse(controller.debugShowsTextRenderer)
        XCTAssertFalse(controller.debugRenderedOutput.contains("echo hello"))
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: ghostty-mirror")
    }

    @MainActor func testGhosttyOwnerDoesNotRenderSnapshotTextWhenSurfaceIsUnavailable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-render-state-text", title: "session title", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: "session-render-state-text", servicePID: 1, childPID: 2, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)

        let host = FakeGhosttySessionHost()
        host.hasSurface = false
        host.snapshotValue = ghosttySnapshot(text: "owner snapshot")
        host.snapshotTextValue = "owner snapshot"
        let controller = makeGhosttyController(sessionID: "session-render-state-text", paths: paths, host: host)

        // An interactive session this pane owns resolves to `.ghosttyOwner` even with no surface yet
        // (see `resolveVisibleRenderer`'s doc comment), so the ended-session snapshot-text fallback never
        // applies while the session is still running.
        XCTAssertTrue(controller.debugShowsTerminalSurface)
        XCTAssertFalse(controller.debugShowsTextRenderer)
        XCTAssertFalse(controller.debugRenderedOutput.contains("owner snapshot"))
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: ghostty-mirror")
    }

    @MainActor func testControllerUpgradesFromFallbackBackendOnceGhosttyMetadataAppears() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let controller = makeGhosttyController(sessionID: "session-upgrade", paths: paths, performInitialRefresh: false)

        XCTAssertTrue(controller.debugShowsInlineControls)

        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-upgrade", backend: .ghosttyEmbedded, title: "backend", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "zsh", createdAt: "2026-05-10T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-upgrade", backend: .ghosttyEmbedded, servicePID: 1, childPID: 4321, state: .running,
                updatedAt: "2026-05-10T00:00:01Z"), paths: paths)
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-10T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-upgrade", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-10T00:00:00Z")

        controller.debugForceRefresh()
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: ghostty-mirror")
        XCTAssertFalse(controller.debugShowsInlineControls)
    }

    @MainActor func testControllerCompactsExportHeavyProcessCommandInSummary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-2", backend: .ghosttyEmbedded, title: "process", workingDirectory: "/Users/test/project", shell: "/bin/zsh",
                command: "export API_PORT=20001; export APP_PORT=20000; export PATH='/usr/bin:/bin'; uv run python -m spaces_e2e_demo",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-2", backend: .ghosttyEmbedded, servicePID: 1, childPID: nil, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)
        try "Traceback...\n".write(toFile: paths.outputPath, atomically: true, encoding: .utf8)

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-2", paths: paths, stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths),
            attachClientAction: persistenceBackedAttachAction(paths), detachClientAction: persistenceBackedDetachAction(paths))
        controller.showEmbedded(focus: true)

        XCTAssertTrue(controller.debugSummary.contains("cwd: "))
        XCTAssertTrue(controller.debugSummary.contains("project"))
        XCTAssertTrue(controller.debugSummary.contains("shell: zsh"))
        XCTAssertTrue(controller.debugSummary.contains("uv run python -m spaces_e2e_demo"))
        XCTAssertFalse(controller.debugSummary.contains("export API_PORT"))
        XCTAssertTrue(controller.debugRendererSummary.contains("Renderer:"))
    }

    @MainActor func testViewerPaneShowsSimplifiedTakeoverShell() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-3", backend: .ghosttyEmbedded, title: "frontend", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "npm run dev", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-3", backend: .ghosttyEmbedded, servicePID: 1, childPID: 4321, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)
        let owner = TerminalClient(
            id: "owner-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Yogesh Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        let viewer = TerminalClient(
            id: "viewer-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.upsertClient(owner, paths: paths)
        try TerminalSessionPersistence.upsertClient(viewer, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-3", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-3", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-09T00:00:01Z")

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-3", paths: paths, stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths),
            preferredAttachmentMode: .viewer, attachClientAction: { _, _ in }, detachClientAction: { _ in })

        XCTAssertEqual(controller.displayTitle, "frontend")
        XCTAssertFalse(controller.debugShowsTerminalSurface)
        XCTAssertFalse(controller.debugShowsInlineControls)
        XCTAssertTrue(controller.debugShowsTakeoverButton)
        // The State-B scrim overlays a centered icon/title/message/button on top of the pane body: the
        // plain-text output view on the terminal background, dimmed underneath. The session's live
        // output is not mirrored here (only the owning client sees it), and the detail header stays
        // permanently hidden for every pane (unrelated to ownership).
        XCTAssertTrue(controller.debugShowsTakeoverMessage)
        XCTAssertEqual(controller.debugTakeoverTitle, "Owned by Yogesh Mac")
        XCTAssertEqual(controller.debugTakeoverMessage, "Take over to view and type here.")
        XCTAssertTrue(controller.debugShowsTextRenderer)
        XCTAssertFalse(controller.debugShowsHeader)
    }

    /// After the owner detaches or its lease expires, a viewer pane's session has no owner at all. The
    /// overlay says exactly that rather than claiming some other device owns it, and Take Over is still
    /// the way this pane becomes the owner.
    @MainActor func testViewerPaneOfAnOwnerlessSessionSaysNoDeviceOwnsIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-ownerless", backend: .ghosttyEmbedded, title: "frontend", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "npm run dev", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-ownerless", backend: .ghosttyEmbedded, servicePID: 1, childPID: 4321, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)
        let viewer = TerminalClient(
            id: "viewer-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.upsertClient(viewer, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-ownerless", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-09T00:00:01Z")

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-ownerless", paths: paths, stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths),
            preferredAttachmentMode: .viewer, attachClientAction: { _, _ in }, detachClientAction: { _ in })

        XCTAssertFalse(controller.debugShowsTerminalSurface)
        XCTAssertTrue(controller.debugShowsTakeoverButton)
        XCTAssertTrue(controller.debugShowsTakeoverMessage)
        XCTAssertEqual(controller.debugTakeoverTitle, "No device owns this terminal")
        XCTAssertEqual(controller.debugTakeoverMessage, "Take over to view and type here.")
    }

    /// `TakeoverScrimView` resolves the theme background under the view's own effective appearance
    /// (`ThemeColorAppKit.activeTheme` returns a dynamic `NSColor`, but a `CALayer` only stores a
    /// resolved `CGColor`), so an aqua/dark-aqua switch while the State-B overlay is showing must
    /// repaint the scrim to the matching theme tint instead of leaving it frozen at whatever appearance
    /// was active when the layer was first created.
    @MainActor func testTakeoverScrimFollowsTheEffectiveAppearance() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-scrim", backend: .ghosttyEmbedded, title: "frontend", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "npm run dev", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-scrim", backend: .ghosttyEmbedded, servicePID: 1, childPID: 4321, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)
        let owner = TerminalClient(
            id: "owner-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Yogesh Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        let viewer = TerminalClient(
            id: "viewer-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.upsertClient(owner, paths: paths)
        try TerminalSessionPersistence.upsertClient(viewer, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-scrim", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-scrim", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-09T00:00:01Z")

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-scrim", paths: paths, stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths),
            preferredAttachmentMode: .viewer, attachClientAction: { _, _ in }, detachClientAction: { _ in })
        let window = makeHostWindow(for: controller)
        XCTAssertTrue(controller.debugShowsTakeoverScrim)

        let expectedLight = NSColor(themeColor: ActiveTheme.descriptor.light.background).withAlphaComponent(0.72).cgColor
        let expectedDark = NSColor(themeColor: ActiveTheme.descriptor.dark.background).withAlphaComponent(0.72).cgColor

        // Assigning `.appearance` drives `viewDidChangeEffectiveAppearance` through the hosted view tree
        // once the window lays out and draws, the same path a live light/dark switch takes.
        controller.view.appearance = NSAppearance(named: .aqua)
        window.layoutIfNeeded()
        controller.view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let lightColor = controller.debugTakeoverScrimColor
        try assertColorsMatch(XCTUnwrap(lightColor), expectedLight)

        controller.view.appearance = NSAppearance(named: .darkAqua)
        window.layoutIfNeeded()
        controller.view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let darkColor = controller.debugTakeoverScrimColor
        try assertColorsMatch(XCTUnwrap(darkColor), expectedDark)

        XCTAssertFalse(colorsApproximatelyMatch(try XCTUnwrap(lightColor), try XCTUnwrap(darkColor)))
    }

    @MainActor func testGhosttyViewerShowsTakeoverStatusWhenNotOwner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-viewer-snapshot", backend: .ghosttyEmbedded, title: "viewer", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-15T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-viewer-snapshot", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-15T00:00:01Z"), paths: paths)
        try "tail-only-content\n".write(toFile: paths.outputPath, atomically: true, encoding: .utf8)
        let owner = TerminalClient(
            id: "owner-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-15T00:00:00Z")
        let viewer = TerminalClient(
            id: "viewer-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-15T00:00:01Z")
        try TerminalSessionPersistence.upsertClient(owner, paths: paths)
        try TerminalSessionPersistence.upsertClient(viewer, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-snapshot", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-15T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-snapshot", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-15T00:00:01Z")

        let controller = makeGhosttyController(
            sessionID: "session-viewer-snapshot", paths: paths, preferredAttachmentMode: .viewer, attachClientAction: { _, _ in },
            detachClientAction: { _ in })

        XCTAssertFalse(controller.debugShowsTerminalSurface)
        // The scrim overlays the pre-existing text-renderer body rather than hiding it.
        XCTAssertTrue(controller.debugShowsTextRenderer)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: takeover status")
        XCTAssertEqual(controller.debugTakeoverTitle, "Owned by Owner Mac")
        XCTAssertEqual(controller.debugTakeoverMessage, "Take over to view and type here.")
    }

    @MainActor func testGhosttyViewerDoesNotMountLiveTerminalSurfaceWhenNotOwner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-viewer-surface", backend: .ghosttyEmbedded, title: "viewer", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-19T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-viewer-surface", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-19T00:00:01Z"), paths: paths)

        let owner = TerminalClient(
            id: "owner-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-19T00:00:00Z")
        let viewer = TerminalClient(
            id: "viewer-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-19T00:00:01Z")
        try TerminalSessionPersistence.upsertClient(owner, paths: paths)
        try TerminalSessionPersistence.upsertClient(viewer, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-surface", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-19T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-surface", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-19T00:00:01Z")

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot(text: "viewer")
        let controller = makeGhosttyController(
            sessionID: "session-viewer-surface", paths: paths, preferredAttachmentMode: .viewer, host: fakeHost, attachClientAction: { _, _ in },
            detachClientAction: { _ in })

        controller.showEmbedded(focus: true)

        XCTAssertFalse(controller.debugShowsTerminalSurface)
        // The scrim overlays the pre-existing text-renderer body rather than hiding it.
        XCTAssertTrue(controller.debugShowsTextRenderer)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: takeover status")
        XCTAssertEqual(controller.debugTakeoverTitle, "Owned by Owner Mac")
        XCTAssertEqual(controller.debugTakeoverMessage, "Take over to view and type here.")
    }

    /// A keystroke into a pane attached as viewer while another client owns the session must do
    /// nothing at all: no send to the daemon, no banner, no input-status message, no queued send for
    /// later. `handleKeyEvent` guards on `preferredAttachmentMode == .owner` before it does anything
    /// else, so a viewer pane's keystroke returns `false` immediately and never reaches the render host
    /// or any other side-effecting path — this pins that contract so a future refactor of the guard
    /// order cannot quietly reintroduce feedback for a non-owner keystroke.
    @MainActor func testGhosttyViewerKeystrokeProducesNoSendAndNoFeedback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-viewer-keystroke", backend: .ghosttyEmbedded, title: "viewer", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-09-10T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-viewer-keystroke", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-09-10T00:00:01Z"), paths: paths)

        let owner = TerminalClient(
            id: "owner-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-09-10T00:00:00Z")
        let viewer = TerminalClient(
            id: "viewer-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-09-10T00:00:01Z")
        try TerminalSessionPersistence.upsertClient(owner, paths: paths)
        try TerminalSessionPersistence.upsertClient(viewer, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-keystroke", client: owner, mode: .owner, paths: paths, attachedAt: "2026-09-10T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-keystroke", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-09-10T00:00:01Z")

        let host = FakeGhosttySessionHost()
        host.hasSurface = false
        let controller = makeGhosttyController(
            sessionID: "session-viewer-keystroke", paths: paths, preferredAttachmentMode: .viewer, host: host, attachClientAction: { _, _ in },
            detachClientAction: { _ in })
        controller.showEmbedded(focus: true)

        // Sanity: this is the "another client owns it" read-only state, not a blank owner pane.
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: takeover status")
        XCTAssertEqual(controller.debugTakeoverTitle, "Owned by Owner Mac")
        XCTAssertFalse(controller.debugBannerVisible)
        let inputStatusBefore = controller.debugInputStatus

        let event = try keyEvent(keyCode: kVK_ANSI_A, characters: "a", modifiers: [])
        XCTAssertFalse(controller.handleKeyEvent(event))

        XCTAssertEqual(host.handleKeyEventCallCount, 0, "a non-owner keystroke must never reach the render host")
        XCTAssertTrue(host.recordedBindingActions.isEmpty)
        // Nothing about the takeover status or banner changes: no "not the owner" message, no beep
        // substitute, nothing that would tell the user their keystroke was noticed at all.
        XCTAssertEqual(controller.debugTakeoverTitle, "Owned by Owner Mac")
        XCTAssertEqual(controller.debugTakeoverMessage, "Take over to view and type here.")
        XCTAssertFalse(controller.debugBannerVisible)
        XCTAssertEqual(controller.debugInputStatus, inputStatusBefore)
    }

    @MainActor func testGhosttyViewerShowsTakeoverStatusUntilOwnershipChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-viewer-loading", backend: .ghosttyEmbedded, title: "viewer", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-15T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-viewer-loading", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-15T00:00:01Z"), paths: paths)
        let owner = TerminalClient(
            id: "owner-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-15T00:00:00Z")
        let viewer = TerminalClient(
            id: "viewer-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-15T00:00:01Z")
        try TerminalSessionPersistence.upsertClient(owner, paths: paths)
        try TerminalSessionPersistence.upsertClient(viewer, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-loading", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-15T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-loading", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-15T00:00:01Z")

        let controller = makeGhosttyController(
            sessionID: "session-viewer-loading", paths: paths, preferredAttachmentMode: .viewer, attachClientAction: { _, _ in },
            detachClientAction: { _ in })

        XCTAssertFalse(controller.debugShowsTerminalSurface)
        // The scrim overlays the pre-existing text-renderer body rather than hiding it.
        XCTAssertTrue(controller.debugShowsTextRenderer)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: takeover status")
        XCTAssertEqual(controller.debugTakeoverTitle, "Owned by Owner Mac")
        XCTAssertEqual(controller.debugTakeoverMessage, "Take over to view and type here.")
    }

    @MainActor func testOwnerSeekingCustomAttachRegistersViewerWhenAnotherClientOwnsSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-owner-seeking-custom", backend: .ghosttyEmbedded, title: "owner-seeking", workingDirectory: "/tmp/work",
                shell: "/bin/zsh", command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-owner-seeking-custom", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-20T00:00:01Z"), paths: paths)

        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-owner-seeking-custom", client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let capture = ClientCapture()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        let controller = makeGhosttyController(
            sessionID: "session-owner-seeking-custom", paths: paths, host: fakeHost,
            attachClientAction: { client, mode in
                capture.attachedClientID = client.id
                capture.attachedMode = mode
                try TerminalSessionPersistence.attachClient(
                    sessionID: "session-owner-seeking-custom", client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:01Z")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        let activeAttachments = try TerminalSessionPersistence.activeAttachments(paths: paths)
        XCTAssertEqual(capture.attachedClientID, controller.clientID)
        XCTAssertEqual(capture.attachedMode, .viewer)
        XCTAssertEqual(activeAttachments.first { $0.mode == .owner }?.clientID, remoteOwner.id)
        XCTAssertEqual(activeAttachments.first { $0.clientID == controller.clientID }?.mode, .viewer)
        XCTAssertEqual(controller.attachmentMode, .viewer)
    }

    @MainActor func testOwnerSeekingPaneReattachesAsOwnerWhenPreviousOwnerDetachedAfterViewerAttach() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-owner-reopen-viewer"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "owner-reopen", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let capture = ClientCapture()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost,
            attachClientAction: { client, mode in
                capture.attachedClientID = client.id
                capture.attachedMode = mode
                capture.attachedModes.append(mode)
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:01Z")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(capture.attachedModes, [.viewer])
        XCTAssertEqual(try TerminalSessionPersistence.activeAttachments(paths: paths).first { $0.clientID == controller.clientID }?.mode, .viewer)
        XCTAssertEqual(controller.attachmentMode, .viewer)

        try TerminalSessionPersistence.detachClient(id: remoteOwner.id, paths: paths, detachedAt: "2026-05-20T00:00:02Z")
        controller.requestOwnershipIfNeeded()
        await controller.debugAwaitPendingClientControl()

        fakeHost.hasSurface = true
        fakeHost.snapshotValue = ghosttySnapshot(text: "owned")
        fakeHost.snapshotTextValue = "owned"
        controller.debugForceRefresh()

        let activeAttachments = try TerminalSessionPersistence.activeAttachments(paths: paths)
        XCTAssertEqual(capture.attachedClientID, controller.clientID)
        XCTAssertEqual(capture.attachedModes, [.viewer, .owner])
        XCTAssertEqual(activeAttachments.first { $0.clientID == controller.clientID }?.mode, .owner)
        XCTAssertNil(activeAttachments.first { $0.mode == .owner && $0.clientID != controller.clientID })
        XCTAssertEqual(controller.attachmentMode, .owner)
        XCTAssertEqual(fakeHost.attachedModes.last, .owner)
        XCTAssertTrue(controller.debugShowsTerminalSurface)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: ghostty-mirror")
    }

    /// A pane's own attachment can disappear without the pane asking for it — stale-client expiry, a
    /// termination detach-all, a daemon that lost it. The attachment broadcast is the only thing that says
    /// so, and the pane re-attaches off it with no user action. Ownership stays where the session says it
    /// is: reclaimed here because nothing else holds it.
    @MainActor func testPaneReattachesAsOwnerAfterItsAttachmentDisappears() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-attachment-lost-ownerless"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "lost", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let capture = ClientCapture()
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths,
            attachClientAction: { client, mode in
                capture.attachedModes.append(mode)
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:02Z")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(capture.attachedModes, [.owner])

        // What stale-client expiry leaves behind: the pane's attachment row is gone and nobody owns the session.
        try TerminalSessionPersistence.detachClient(id: controller.clientID, paths: paths, detachedAt: "2026-05-20T00:01:05Z")
        controller.debugForceRefresh()
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(capture.attachedModes, [.owner, .owner], "the pane must reattach itself exactly once, at the mode it held")
        XCTAssertEqual(try TerminalSessionPersistence.activeAttachments(paths: paths).first { $0.clientID == controller.clientID }?.mode, .owner)
        XCTAssertEqual(controller.attachmentMode, .owner)

        controller.debugForceRefresh()
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(capture.attachedModes, [.owner, .owner], "a confirmed attachment must not draw further reattaches")
    }

    @MainActor func testPaneReattachesAsViewerAfterItsAttachmentDisappearsWhileAnotherClientOwnsTheSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-attachment-lost-taken-over"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "lost", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let capture = ClientCapture()
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths,
            attachClientAction: { client, mode in
                capture.attachedModes.append(mode)
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:02Z")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(capture.attachedModes, [.owner])

        try TerminalSessionPersistence.detachClient(id: controller.clientID, paths: paths, detachedAt: "2026-05-20T00:01:05Z")
        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:01:06Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:01:06Z")
        controller.debugForceRefresh()
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(capture.attachedModes, [.owner, .viewer], "a pane whose attachment expired must not displace the session's new owner")
        XCTAssertEqual(try TerminalSessionPersistence.activeAttachments(paths: paths).first { $0.mode == .owner }?.clientID, remoteOwner.id)
        XCTAssertEqual(controller.attachmentMode, .viewer)
    }

    @MainActor func testRequestOwnershipDoesNotAttachAgainWhenAlreadyActiveOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-already-owner"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "already-owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let capture = ClientCapture()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = true
        fakeHost.snapshotValue = ghosttySnapshot(text: "owned")
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost, performInitialRefresh: false,
            attachClientAction: { client, mode in
                capture.attachedClientID = client.id
                capture.attachedMode = mode
                capture.attachedModes.append(mode)
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:0\(capture.attachedModes.count)Z")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(capture.attachedModes, [.owner])
        XCTAssertEqual(try TerminalSessionPersistence.activeAttachments(paths: paths).first { $0.clientID == controller.clientID }?.mode, .owner)

        controller.requestOwnershipIfNeeded()

        // Draining proves the negative: a second attach queued by the reclaim would have run by now.
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(capture.attachedModes, [.owner])
        XCTAssertEqual(controller.attachmentMode, .owner)
        XCTAssertEqual(fakeHost.attachedModes.last, .owner)
    }

    /// Relaunch reclaim: a pane built with the owner client id this device stored on its prior launch
    /// matches the daemon's orphaned owner attachment left behind by the killed instance, as long as its
    /// lease has not yet lapsed. `currentOwnerClient?.id == client.id` so the pane silently adopts that
    /// owner attachment — no daemon re-attach, no viewer/takeover UI.
    @MainActor func testReusedOwnerClientIDReclaimsOrphanedOwnerAttachmentSilently() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-relaunch-reclaim"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "relaunch", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        // The dead instance's owner attachment: a local window client that still owns the session.
        let reusedClientID = "reused-local-owner"
        let orphanedOwner = TerminalClient(
            id: reusedClientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Studio Mac"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: orphanedOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let capture = ClientCapture()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot(text: "owned")
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost, reusableOwnerClientID: reusedClientID,
            attachClientAction: { client, mode in
                capture.attachedModes.append(mode)
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:02Z")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)

        let activeAttachments = try TerminalSessionPersistence.activeAttachments(paths: paths)
        XCTAssertEqual(controller.clientID, reusedClientID)
        // No daemon re-attach: the pane recognized itself as the existing owner attachment.
        XCTAssertTrue(capture.attachedModes.isEmpty)
        XCTAssertEqual(controller.attachmentMode, .owner)
        XCTAssertEqual(activeAttachments.first { $0.mode == .owner }?.clientID, reusedClientID)
        XCTAssertNil(activeAttachments.first { $0.mode == .owner && $0.clientID != reusedClientID })
        XCTAssertEqual(fakeHost.attachedModes.last, .owner)
        XCTAssertTrue(controller.debugShowsTerminalSurface)
        XCTAssertFalse(controller.debugShowsTakeoverButton)
    }

    /// Cross-device safety: a stored owner client id that does NOT match the session's current owner
    /// (another device owns it) never reclaims ownership. The pane attaches as a viewer and leaves the
    /// current owner and the manual takeover UI unchanged — a stale local mapping is inert.
    @MainActor func testStoredOwnerClientIDForForeignOwnerStillAttachesAsViewer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-foreign-owner"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "foreign", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let foreignOwner = TerminalClient(
            id: "other-device-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: foreignOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let capture = ClientCapture()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        // A stale stored id from a prior local attachment; it differs from the foreign current owner.
        let staleStoredClientID = "stale-local-id"
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost, reusableOwnerClientID: staleStoredClientID,
            attachClientAction: { client, mode in
                capture.attachedClientID = client.id
                capture.attachedMode = mode
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:02Z")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        let activeAttachments = try TerminalSessionPersistence.activeAttachments(paths: paths)
        XCTAssertEqual(controller.clientID, staleStoredClientID)
        XCTAssertEqual(capture.attachedMode, .viewer)
        XCTAssertEqual(activeAttachments.first { $0.mode == .owner }?.clientID, foreignOwner.id)
        XCTAssertEqual(activeAttachments.first { $0.clientID == staleStoredClientID }?.mode, .viewer)
        XCTAssertEqual(controller.attachmentMode, .viewer)
    }

    @MainActor func testOwnerSeekingPanePromotesWhenBlockingOwnerDetachesAfterViewerAttach() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-owner-detached-after-viewer"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "owner-reopen", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let capture = ClientCapture()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = true
        fakeHost.snapshotValue = ghosttySnapshot(text: "owned")
        fakeHost.snapshotTextValue = "owned"
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost,
            attachClientAction: { client, mode in
                capture.attachedClientID = client.id
                capture.attachedMode = mode
                capture.attachedModes.append(mode)
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:\(capture.attachedModes.count)Z")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(capture.attachedModes, [.viewer])
        XCTAssertEqual(controller.attachmentMode, .viewer)

        try TerminalSessionPersistence.detachClient(id: remoteOwner.id, paths: paths, detachedAt: "2026-05-20T00:00:02Z")
        controller.debugForceRefresh()
        await controller.debugAwaitPendingClientControl()
        // The owner attach lands after the refresh that issued it, so what promotes the pane's own
        // presentation is the next refresh — in the app, the attachment-state broadcast the daemon
        // sends when the attach lands.
        controller.debugForceRefresh()

        let activeAttachments = try TerminalSessionPersistence.activeAttachments(paths: paths)
        XCTAssertEqual(capture.attachedClientID, controller.clientID)
        XCTAssertEqual(capture.attachedModes, [.viewer, .owner])
        XCTAssertEqual(activeAttachments.first { $0.clientID == controller.clientID }?.mode, .owner)
        XCTAssertEqual(controller.attachmentMode, .owner)
        XCTAssertEqual(fakeHost.attachedModes.last, .owner)
    }

    @MainActor func testOwnerSeekingPaneKeepsOwnerRequestAfterViewerMirrorDuringFocusRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-owner-viewer-mirror"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "owner-mirror", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let capture = ClientCapture()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost,
            attachClientAction: { client, mode in
                capture.attachedClientID = client.id
                capture.attachedMode = mode
                capture.attachedModes.append(mode)
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:\(capture.attachedModes.count)Z")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        try TerminalSessionPersistence.detachClient(id: remoteOwner.id, paths: paths, detachedAt: "2026-05-20T00:00:02Z")
        controller.requestOwnershipIfNeeded()
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(capture.attachedModes, [.viewer, .owner])
        XCTAssertEqual(try TerminalSessionPersistence.activeAttachments(paths: paths).first { $0.clientID == controller.clientID }?.mode, .owner)

        let mirroredViewer = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window"), connectedAt: "2026-05-20T00:00:03Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: mirroredViewer, mode: .viewer, paths: paths, attachedAt: "2026-05-20T00:00:03Z")

        controller.debugForceRefreshSkippingOwnerAttach()

        XCTAssertEqual(controller.attachmentMode, .owner)
        XCTAssertEqual(capture.attachedModes, [.viewer, .owner])
        XCTAssertEqual(try TerminalSessionPersistence.activeAttachments(paths: paths).first { $0.clientID == controller.clientID }?.mode, .viewer)

        controller.debugForceRefresh()
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(capture.attachedClientID, controller.clientID)
        XCTAssertEqual(capture.attachedModes, [.viewer, .owner, .owner])
        XCTAssertEqual(try TerminalSessionPersistence.activeAttachments(paths: paths).first { $0.clientID == controller.clientID }?.mode, .owner)
        XCTAssertEqual(controller.attachmentMode, .owner)
    }

    @MainActor func testOwnerPaneDoesNotReclaimOwnershipAfterRemoteTakeoverDuringPassiveRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-remote-retakeover"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "retakeover", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let capture = ClientCapture()
        let fakeHost = FakeGhosttySessionHost()
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost,
            attachClientAction: { client, mode in
                capture.attachedClientID = client.id
                capture.attachedMode = mode
                capture.attachedModes.append(mode)
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:\(capture.attachedModes.count)Z")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(capture.attachedModes, [.owner])

        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPhone", hostName: "iphone", deviceName: "iPhone"),
            connectedAt: "2026-05-20T00:00:02Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .viewer, paths: paths, attachedAt: "2026-05-20T00:00:02Z")
        try TerminalSessionPersistence.transferOwnership(
            sessionID: sessionID, newOwnerClientID: remoteOwner.id, paths: paths, transferredAt: "2026-05-20T00:00:03Z")

        controller.debugAttachLocalClientIfNeeded()
        await controller.debugAwaitPendingClientControl()
        controller.debugForceRefresh()
        controller.debugForceRefresh()
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(capture.attachedModes, [.owner, .viewer])
        XCTAssertEqual(controller.attachmentMode, .viewer)
        let activeAttachments = try TerminalSessionPersistence.activeAttachments(paths: paths)
        XCTAssertEqual(activeAttachments.first { $0.clientID == remoteOwner.id }?.mode, .owner)
        XCTAssertEqual(activeAttachments.first { $0.clientID == controller.clientID }?.mode, .viewer)
    }

    @MainActor func testOwnerSeekingPaneRequestsTakeoverAfterShowWhenAnotherClientOwnsSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-owner-seeking", backend: .ghosttyEmbedded, title: "owner-seeking", workingDirectory: "/tmp/work",
                shell: "/bin/zsh", command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-owner-seeking", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-20T00:00:01Z"), paths: paths)

        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-owner-seeking", client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false

        let controller = makeGhosttyController(
            sessionID: "session-owner-seeking", paths: paths, host: fakeHost,
            takeoverAction: { clientID in
                try TerminalSessionPersistence.transferOwnership(
                    sessionID: "session-owner-seeking", newOwnerClientID: clientID, paths: paths, transferredAt: "2026-05-20T00:00:02Z")
                return TerminalControlResponse(ok: true, message: "Took over ownership.")
            }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(controller.attachmentMode, .viewer)
        XCTAssertFalse(controller.debugShowsTerminalSurface)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: takeover status")
        XCTAssertEqual(controller.debugTakeoverTitle, "Owned by iPad Pro 13-inch (M5)")
        XCTAssertEqual(controller.debugTakeoverMessage, "Take over to view and type here.")
        XCTAssertEqual(try TerminalSessionPersistence.activeAttachments(paths: paths).first { $0.clientID == controller.clientID }?.mode, .viewer)

        controller.requestOwnershipIfNeeded()
        XCTAssertTrue(controller.debugTakeoverPending)
        XCTAssertFalse(controller.debugShowsTakeoverButton)
        XCTAssertFalse(controller.debugShowsTakeoverMessage)

        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            controller.debugForceRefresh()
            if controller.attachmentMode == .owner && !controller.debugTakeoverPending { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        fakeHost.hasSurface = true
        fakeHost.snapshotValue = ghosttySnapshot(text: "owned")
        fakeHost.snapshotTextValue = "owned"
        controller.debugForceRefresh()

        XCTAssertEqual(controller.attachmentMode, .owner)
        XCTAssertTrue(controller.debugShowsTerminalSurface)
        XCTAssertFalse(controller.debugShowsTextRenderer)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: ghostty-mirror")
        XCTAssertEqual(fakeHost.attachedModes.last, .owner)
    }

    /// An active owner attachment can name a client id that is missing from `snapshot.clients` (for
    /// example, a takeover racing this Mac's own next state fetch). `activeOwnerClient(snapshot:)`
    /// resolves a client row before it will recognize a different owner, so that gap must not make the
    /// takeover decision fall through to a plain attach: the whole point of an owner-mode
    /// `requestOwnershipIfNeeded()` is to preempt whichever client currently holds the attachment.
    @MainActor func testRequestOwnershipTakesOverWhenOwnerAttachmentHasNoMatchingClientRow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-orphaned-owner"
        let launchConfiguration = TerminalSessionLaunchConfiguration(
            sessionID: sessionID, backend: .ghosttyEmbedded, title: "orphaned", workingDirectory: "/tmp/orphaned", shell: "/bin/zsh", command: nil,
            createdAt: "2026-08-30T00:00:00Z", workspaceID: "workspace-1", kind: .shell)
        let runtimeState = TerminalSessionRuntimeState(
            sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 7, childPID: 8, state: .running, updatedAt: "2026-08-30T00:00:01Z",
            title: "orphaned", workingDirectory: "/tmp/orphaned", columns: 80, rows: 24)
        // The owner attachment names "vanished-owner", but `clients` carries no row for it: exactly the
        // partial snapshot `activeOwnerClient(snapshot:)` cannot resolve.
        let ownerAttachment = TerminalAttachment(sessionID: sessionID, clientID: "vanished-owner", mode: .owner, attachedAt: "2026-08-30T00:00:00Z")
        let provider = FakeTerminalSessionStateProvider(
            launchConfiguration: launchConfiguration, runtimeState: runtimeState,
            attachmentSnapshot: TerminalSessionAttachmentSnapshot(clients: [], attachments: [ownerAttachment]))
        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot()
        let attempts = TakeoverAttemptRecorder()
        let controller = TerminalSessionPaneViewController(
            sessionID: sessionID, paths: .init(rootDirectory: root.path), stateProvider: provider, preferredAttachmentMode: .owner,
            performInitialRefresh: false,
            takeoverAction: { clientID in
                _ = attempts.record(clientID: clientID)
                return TerminalControlResponse(ok: true, message: "Took over ownership.")
            }, attachClientAction: { _, _ in }, detachClientAction: { _ in }, sessionHostProvider: { _, _ in host })

        controller.requestOwnershipIfNeeded()
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(attempts.count, 1, "a missing client row for the active owner attachment must not skip the takeover")
    }

    /// The takeover must reach the daemon behind the attach the same show issued. Sent independently it
    /// could overtake it, and the daemon would either refuse a takeover naming a client it has not seen
    /// attach or grant it and then let the late viewer attach demote this client straight back.
    @MainActor func testTakeoverAfterShowReachesTheDaemonBehindTheQueuedAttach() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-takeover-order"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "takeover-order", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let recorder = GatedControlSendRecorder()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost,
            attachClientAction: { client, mode in
                recorder.recordAfterGate("attach:\(mode.rawValue)")
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:02Z")
            },
            takeoverAction: { clientID in
                recorder.record("takeover")
                try TerminalSessionPersistence.transferOwnership(
                    sessionID: sessionID, newOwnerClientID: clientID, paths: paths, transferredAt: "2026-05-20T00:00:03Z")
                return TerminalControlResponse(ok: true, message: "Took over ownership.")
            }, detachClientAction: { _ in recorder.record("detach") })

        controller.showEmbedded(focus: true)
        controller.requestOwnershipIfNeeded()

        XCTAssertTrue(controller.debugTakeoverPending)
        XCTAssertTrue(recorder.recorded.isEmpty)

        recorder.openGate()
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(recorder.recorded, ["attach:\(TerminalAttachmentMode.viewer.rawValue)", "takeover"])
        XCTAssertEqual(try TerminalSessionPersistence.activeAttachments(paths: paths).first { $0.mode == .owner }?.clientID, controller.clientID)
    }

    /// The retry timeout measures a takeover that is sending, not one waiting its turn behind other
    /// controls. A takeover queued behind a slow attach has asked the daemon for nothing yet, so a
    /// re-request must leave it alone: treating the wait as the attempt would put a second takeover on
    /// the wire, whose late answer can contradict the first after ownership was already granted.
    @MainActor func testTakeoverQueuedBehindAnAttachIsNotRetriedAsStale() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-takeover-queued"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "queued-takeover", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let recorder = GatedControlSendRecorder()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost,
            attachClientAction: { client, mode in
                recorder.record("attach:\(mode.rawValue)")
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:02Z")
            },
            takeoverAction: { clientID in
                recorder.record("takeover")
                try TerminalSessionPersistence.transferOwnership(
                    sessionID: sessionID, newOwnerClientID: clientID, paths: paths, transferredAt: "2026-05-20T00:00:03Z")
                return TerminalControlResponse(ok: true, message: "Took over ownership.")
            }, detachClientAction: { _ in recorder.record("detach") })

        controller.showEmbedded(focus: true)
        controller.requestOwnershipIfNeeded()
        XCTAssertTrue(controller.debugTakeoverPending)
        XCTAssertTrue(recorder.recorded.isEmpty)

        // Long past the retry timeout, but the queued takeover has not started sending, so this must be
        // refused rather than queue a second one behind it.
        controller.takeOverOwnership(now: Date(timeIntervalSinceNow: 3600))

        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(recorder.recorded, ["attach:\(TerminalAttachmentMode.viewer.rawValue)", "takeover"])
        XCTAssertFalse(controller.debugTakeoverPending)
        XCTAssertEqual(try TerminalSessionPersistence.activeAttachments(paths: paths).first { $0.mode == .owner }?.clientID, controller.clientID)
    }

    /// A cold open presents the pane's content immediately, but its host must not act as the owner
    /// until the daemon has confirmed the attach: an interactive host sends keystrokes and its
    /// owner-attach viewport on its own queues, and those would reach the daemon ahead of the attach
    /// and be refused. The host is attached as a viewer meanwhile — the pane still renders — and flips
    /// to owner when the attach lands.
    @MainActor func testColdOpenHoldsTheHostAtViewerUntilTheAttachIsConfirmed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-cold-open-interactivity"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "cold-open", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let recorder = GatedControlSendRecorder()
        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = true
        fakeHost.snapshotValue = ghosttySnapshot(text: "cold")
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost,
            attachClientAction: { client, mode in
                recorder.recordAfterGate("attach:\(mode.rawValue)")
                try TerminalSessionPersistence.attachClient(
                    sessionID: sessionID, client: client, mode: mode, paths: paths, attachedAt: "2026-05-20T00:00:02Z")
            }, detachClientAction: { _ in recorder.record("detach") })

        controller.showEmbedded(focus: true)

        // The host's attachment mode is what governs whether it accepts input and sends the
        // owner-attach viewport, so a viewer attach is the pane presenting a non-interactive host.
        XCTAssertEqual(fakeHost.attachedModes, [.viewer])
        XCTAssertTrue(controller.debugShowsTerminalSurface)

        recorder.openGate()
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(recorder.recorded, ["attach:\(TerminalAttachmentMode.owner.rawValue)"])
        XCTAssertEqual(fakeHost.attachedModes, [.viewer, .owner])
        XCTAssertTrue(controller.debugShowsTerminalSurface)
    }

    @MainActor func testOwnerSeekingPaneRestoresTakeoverControlsAfterFailedOwnerRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-owner-seeking-failed-takeover"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "owner-seeking", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro 13-inch (M5)"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost,
            takeoverAction: { _ in TerminalControlResponse(ok: false, message: "Takeover denied.") }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        XCTAssertEqual(controller.attachmentMode, .viewer)
        XCTAssertTrue(controller.debugShowsTakeoverButton)
        XCTAssertTrue(controller.debugTakeoverEnabled)

        controller.requestOwnershipIfNeeded()
        XCTAssertTrue(controller.debugTakeoverPending)
        XCTAssertFalse(controller.debugShowsTakeoverButton)

        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            if !controller.debugTakeoverPending { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertFalse(controller.debugTakeoverPending)
        XCTAssertEqual(controller.attachmentMode, .viewer)
        XCTAssertTrue(controller.debugShowsTakeoverMessage)
        XCTAssertTrue(controller.debugShowsTakeoverButton)
        XCTAssertTrue(controller.debugTakeoverEnabled)
        XCTAssertEqual(controller.debugInputStatus, "Takeover denied.")
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: takeover status")
    }

    /// Clicking Take Over puts the pane into the same waiting presentation an owner-preferred open uses
    /// while its request is outstanding: the overlay (scrim, "Owned by …", the button) gives way to the
    /// plain "Waiting for terminal ownership…" line, since this pane is the one trying to become owner.
    @MainActor func testClickingTakeOverShowsTheWaitingLineInsteadOfTheOverlayUntilTheDaemonAnswers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-takeover-waiting"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "takeover-waiting", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)
        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPhone", hostName: "iphone", deviceName: "iPhone 17 Pro"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        let attempts = TakeoverAttemptRecorder()
        let releaseAttempt = DispatchSemaphore(value: 0)
        defer { releaseAttempt.signal() }
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, preferredAttachmentMode: .viewer, host: fakeHost,
            takeoverAction: { clientID in
                _ = attempts.record(clientID: clientID)
                _ = releaseAttempt.wait(timeout: .now() + 10)
                try TerminalSessionPersistence.transferOwnership(
                    sessionID: sessionID, newOwnerClientID: clientID, paths: paths, transferredAt: "2026-05-20T00:00:02Z")
                return TerminalControlResponse(ok: true, message: "Took over ownership.")
            }, detachClientAction: { _ in })
        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()
        controller.debugForceRefresh()
        XCTAssertTrue(controller.debugShowsTakeoverScrim)
        XCTAssertEqual(controller.debugTakeoverTitle, "Owned by iPhone 17 Pro")

        controller.takeOverOwnership()
        let entryDeadline = Date().addingTimeInterval(5)
        while attempts.count == 0 && Date() < entryDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(attempts.count, 1)
        XCTAssertTrue(controller.debugTakeoverPending)

        controller.debugForceRefresh()
        XCTAssertFalse(controller.debugShowsTakeoverScrim)
        XCTAssertFalse(controller.debugShowsTakeoverMessage)
        XCTAssertTrue(controller.debugRenderedOutput.contains("Waiting for terminal ownership"))

        fakeHost.hasSurface = true
        fakeHost.snapshotValue = ghosttySnapshot(text: "owned")
        fakeHost.snapshotTextValue = "owned"
        releaseAttempt.signal()
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            controller.debugForceRefresh()
            if controller.attachmentMode == .owner && !controller.debugTakeoverPending { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(controller.attachmentMode, .owner)
        XCTAssertFalse(controller.debugShowsTakeoverScrim)
    }

    @MainActor func testTakeoverRetrySupersedesStalePendingAttempt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let sessionID = "session-stale-takeover"
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "stale-takeover", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-20T00:00:01Z"),
            paths: paths)

        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPhone", hostName: "iphone", deviceName: "iPhone 17 Pro"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        let attempts = TakeoverAttemptRecorder()
        let releaseFirstAttempt = DispatchSemaphore(value: 0)
        defer { releaseFirstAttempt.signal() }

        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: fakeHost,
            takeoverAction: { clientID in
                let attempt = attempts.record(clientID: clientID)
                if attempt == 1 {
                    _ = releaseFirstAttempt.wait(timeout: .now() + 10)
                    try TerminalSessionPersistence.transferOwnership(
                        sessionID: sessionID, newOwnerClientID: clientID, paths: paths, transferredAt: "2026-05-20T00:00:03Z")
                    return TerminalControlResponse(ok: true, message: "Late stale takeover.")
                }
                try TerminalSessionPersistence.transferOwnership(
                    sessionID: sessionID, newOwnerClientID: clientID, paths: paths, transferredAt: "2026-05-20T00:00:02Z")
                return TerminalControlResponse(ok: true, message: "Took over ownership.")
            }, detachClientAction: { _ in })
        controller.showEmbedded(focus: true)
        // The show's viewer attach rides the same control queue as the takeovers below, so letting it
        // finish first keeps what follows about the takeovers alone.
        await controller.debugAwaitPendingClientControl()

        controller.requestOwnershipIfNeeded()
        // Every queued control checks in on the main actor before it sends, so waiting for the first
        // takeover to start has to yield the main actor rather than block it.
        let entryDeadline = Date().addingTimeInterval(5)
        while attempts.count == 0 && Date() < entryDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(attempts.count, 1)
        XCTAssertTrue(controller.debugTakeoverPending)
        XCTAssertFalse(controller.debugTakeoverEnabled)

        fakeHost.hasSurface = true
        fakeHost.snapshotValue = ghosttySnapshot(text: "owned")
        fakeHost.snapshotTextValue = "owned"
        controller.debugSetTakeoverAttemptStartedAt(Date(timeIntervalSinceNow: -60))
        controller.takeOverOwnership()
        // The retry is issued while the stale attempt is still outstanding and rides the same control
        // queue, so it reaches the daemon behind it: releasing the stale one here is what lets the
        // retry send at all, and its late success then has to lose to the retry's.
        releaseFirstAttempt.signal()

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            controller.debugForceRefresh()
            if attempts.count >= 2 && controller.attachmentMode == .owner && !controller.debugTakeoverPending { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(controller.attachmentMode, .owner)
        XCTAssertFalse(controller.debugTakeoverPending)
        XCTAssertTrue(controller.debugShowsTerminalSurface)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: ghostty-mirror")
    }

    @MainActor func testGhosttyOwnerDemotionToViewerReleasesRendererSurfaceAndShowsTakeoverStatus() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-owner-to-viewer", backend: .ghosttyEmbedded, title: "viewer", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-19T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-owner-to-viewer", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-19T00:00:01Z"), paths: paths)

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot(text: "viewer")
        let controller = makeGhosttyController(sessionID: "session-owner-to-viewer", paths: paths, host: fakeHost)

        let currentOwner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-19T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-owner-to-viewer", client: currentOwner, mode: .owner, paths: paths, attachedAt: "2026-05-19T00:00:00Z")

        controller.showEmbedded(focus: true)
        let initialAttachCount = fakeHost.attachCount

        let otherClient = TerminalClient(id: "other-owner", kind: .remote, identity: .init(label: "iPad"), connectedAt: "2026-05-19T00:00:02Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-owner-to-viewer", client: otherClient, mode: .viewer, paths: paths, attachedAt: "2026-05-19T00:00:02Z")
        try TerminalSessionPersistence.transferOwnership(
            sessionID: "session-owner-to-viewer", newOwnerClientID: otherClient.id, paths: paths, transferredAt: "2026-05-19T00:00:03Z")

        controller.debugForceRefresh()

        XCTAssertEqual(controller.attachmentMode, .viewer)
        XCTAssertEqual(fakeHost.attachCount, initialAttachCount)
        XCTAssertTrue(fakeHost.didReleaseSurface)
        XCTAssertFalse(controller.debugShowsTerminalSurface)
        // The scrim overlays the pre-existing text-renderer body rather than hiding it (the released
        // ghostty surface leaves this pane showing its output-view fallback underneath).
        XCTAssertTrue(controller.debugShowsTextRenderer)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: takeover status")
        XCTAssertEqual(controller.debugTakeoverTitle, "Owned by iPad")
        XCTAssertEqual(controller.debugTakeoverMessage, "Take over to view and type here.")
    }

    @MainActor func testGhosttyViewerShowsFinalRenderAfterSessionExit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-viewer-final-output", backend: .ghosttyEmbedded, title: "viewer", workingDirectory: "/tmp/work",
                shell: "/bin/zsh", command: "false", createdAt: "2026-05-15T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-viewer-final-output", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .exited,
                updatedAt: "2026-05-15T00:00:01Z"), paths: paths)
        try "output log tail should not render\n".write(toFile: paths.outputPath, atomically: true, encoding: .utf8)
        let owner = TerminalClient(
            id: "owner-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-15T00:00:00Z")
        let viewer = TerminalClient(
            id: "viewer-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-15T00:00:01Z")
        try TerminalSessionPersistence.upsertClient(owner, paths: paths)
        try TerminalSessionPersistence.upsertClient(viewer, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-final-output", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-15T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-final-output", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-15T00:00:01Z")

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        fakeHost.snapshotValue = ghosttySnapshot(text: "command failed")
        fakeHost.debugVisibleSurfaceTextValue = "command failed"
        let controller = makeGhosttyController(
            sessionID: "session-viewer-final-output", paths: paths, preferredAttachmentMode: .viewer, host: fakeHost, attachClientAction: { _, _ in },
            detachClientAction: { _ in })
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("pane-copy-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        controller.pasteboardOverrideForTesting = pasteboard

        XCTAssertTrue(controller.debugShowsTerminalSurface)
        XCTAssertFalse(controller.debugShowsTextRenderer)
        XCTAssertFalse(controller.debugShowsHeader)
        XCTAssertFalse(controller.debugShowsTakeoverButton)
        XCTAssertFalse(controller.debugShowsTakeoverMessage)
        XCTAssertTrue(normalizedRenderedOutput(controller.debugStateDump().renderedOutput).contains("command failed"))
        XCTAssertFalse(normalizedRenderedOutput(controller.debugStateDump().renderedOutput).contains("output log tail should not render"))
        XCTAssertEqual(normalizedRenderedOutput(controller.debugRenderedOutput), "command failed")
        pasteboard.clearContents()
        controller.selectAll(nil)
        controller.copy(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), "command failed")
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: final Ghostty render")
    }

    @MainActor func testGhosttyOwnerPaneHidesInlineControls() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-4", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: "session-4", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)
        let controller = makeGhosttyController(sessionID: "session-4", paths: paths)

        XCTAssertFalse(controller.debugShowsInlineControls)
        XCTAssertFalse(controller.debugShowsTakeoverButton)
        XCTAssertFalse(controller.debugShowsRendererLabel)
        XCTAssertFalse(controller.debugShowsTitleLabel)
        XCTAssertFalse(controller.debugShowsSummaryLabel)
        XCTAssertFalse(controller.debugShowsStateLabel)
        XCTAssertFalse(controller.debugShowsHeader)
        XCTAssertEqual(controller.debugState, "state: running    child: 22")
    }

    @MainActor func testGhosttyOwnerIgnoresInlineSubmitStatusWhenControlsAreHidden() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-4b", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "zsh",
                createdAt: "2026-05-10T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-4b", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-10T00:00:01Z"),
            paths: paths)
        let controller = makeGhosttyController(sessionID: "session-4b", paths: paths)

        controller.debugSubmitInput()

        XCTAssertEqual(controller.debugInputStatus, "")
        XCTAssertFalse(controller.debugShowsInputStatus)
    }

    @MainActor func testGhosttyOwnerShowsHeaderWhenRuntimeStateNeedsStatus() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-owner-status", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-owner-status", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .exited,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)
        let controller = makeGhosttyController(sessionID: "session-owner-status", paths: paths)

        XCTAssertFalse(controller.debugShowsHeader)
        XCTAssertTrue(controller.debugShowsSummaryLabel)
        XCTAssertTrue(controller.debugShowsStateLabel)
        XCTAssertTrue(controller.debugState.contains("state: exited"))
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: final Ghostty render")
    }

    @MainActor func testGhosttyViewerHidesTakeoverWhenSessionIsNotRunning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-viewer-exited", backend: .ghosttyEmbedded, title: "viewer", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-viewer-exited", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .exited,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)
        let owner = TerminalClient(
            id: "owner-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        let viewer = TerminalClient(
            id: "viewer-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-09T00:00:01Z")
        try TerminalSessionPersistence.upsertClient(owner, paths: paths)
        try TerminalSessionPersistence.upsertClient(viewer, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-exited", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-exited", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-09T00:00:01Z")

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-viewer-exited", paths: paths, stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths),
            preferredAttachmentMode: .viewer, attachClientAction: { _, _ in }, detachClientAction: { _ in })

        XCTAssertFalse(controller.debugShowsTakeoverButton)
        XCTAssertFalse(controller.debugTakeoverEnabled)
        XCTAssertTrue(controller.debugShowsTextRenderer)
        XCTAssertFalse(controller.debugShowsHeader)
        XCTAssertFalse(controller.debugShowsTakeoverMessage)
        XCTAssertTrue(controller.debugRenderedOutput.contains("Terminal render unavailable."))
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: unavailable")
    }

    @MainActor func testGhosttyCustomOwnerRouteShowsPreparingForStartingSessionWithoutAttaching() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-starting-remote", backend: .ghosttyEmbedded, title: "shell-1", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-06-22T12:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-starting-remote", backend: .ghosttyEmbedded, servicePID: 1, childPID: nil, state: .starting,
                updatedAt: "2026-06-22T12:00:00Z"), paths: paths)
        let capture = ClientCapture()
        let controller = makeGhosttyController(
            sessionID: "session-starting-remote", paths: paths, preferredAttachmentMode: .owner,
            attachClientAction: { _, mode in capture.attachedModes.append(mode) }, detachClientAction: { _ in })

        controller.showEmbedded(focus: true)

        XCTAssertTrue(capture.attachedModes.isEmpty)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: takeover status")
        XCTAssertTrue(controller.debugRenderedOutput.contains("Preparing terminal"))
        XCTAssertFalse(controller.debugShowsTakeoverButton)
        XCTAssertFalse(controller.debugTakeoverEnabled)
    }

    @MainActor func testGhosttyOwnerStatusShellDisablesInlineInputWhenSessionIsNotRunning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-script-exited", title: "script", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: "session-script-exited", servicePID: 1, childPID: 22, state: .exited, updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-script-exited", paths: paths, stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths),
            attachClientAction: persistenceBackedAttachAction(paths), detachClientAction: persistenceBackedDetachAction(paths))

        XCTAssertFalse(controller.debugShowsInlineControls)
        XCTAssertFalse(controller.debugInlineInputEnabled)
    }

    @MainActor func testGhosttyOwnerUsesLiveSurfaceBodyWithoutRefreshingFallbackTail() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-owner-surface", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-owner-surface", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)
        try "owner output should stay on the live surface\n".write(toFile: paths.outputPath, atomically: true, encoding: .utf8)

        let controller = makeGhosttyController(sessionID: "session-owner-surface", paths: paths)
        let window = makeHostWindow(for: controller)
        controller.showEmbedded(focus: true)
        window.layoutIfNeeded()
        controller.debugForceRefresh()

        XCTAssertEqual(controller.debugRendererSummary, "Renderer: ghostty-mirror")
        XCTAssertEqual(controller.debugRenderedOutput, "")
        XCTAssertGreaterThan(controller.debugTerminalContainerWidth, 0)
        XCTAssertGreaterThanOrEqual(controller.debugTerminalContainerWidth, controller.debugBodyWidth - 2)
        XCTAssertGreaterThanOrEqual(controller.debugTerminalContainerWidth, controller.view.frame.width - 2)
    }

    @MainActor func testDebugStateDumpPrefersVisibleSurfaceOverStaleSessionSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-visible-debug-dump", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-29T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-visible-debug-dump", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-29T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.sessionSnapshotTextValue = "stale session snapshot"
        host.debugVisibleSurfaceTextValue = "fresh visible surface"
        let controller = makeGhosttyController(sessionID: "session-visible-debug-dump", paths: paths, host: host)
        controller.showEmbedded(focus: true)
        controller.debugForceRefresh()

        XCTAssertTrue(controller.debugShowsTerminalSurface)
        XCTAssertEqual(controller.debugStateDump().renderedOutput, "fresh visible surface")
    }

    @MainActor func testDebugStateDumpPrefersGhosttySnapshotGridOverSurfaceReadText() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-snapshot-debug-dump", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-29T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-snapshot-debug-dump", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-29T00:00:01Z"), paths: paths)

        let snapshot = ghosttySnapshot(text: "OpenAI Codex")
        let host = FakeGhosttySessionHost()
        host.snapshotValue = snapshot
        host.debugVisibleSurfaceTextValue = "stale shell prompt"
        let controller = makeGhosttyController(sessionID: "session-snapshot-debug-dump", paths: paths, host: host)
        controller.showEmbedded(focus: true)
        controller.debugForceRefresh()

        XCTAssertTrue(controller.debugShowsTerminalSurface)
        XCTAssertEqual(controller.debugStateDump().renderedOutput, GhosttyTerminalSnapshotGrid.fullPlainText(for: snapshot))
    }

    @MainActor func testGhosttyOwnerShowPrefersLiveTerminalViewAsFirstResponder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-owner-first-responder", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work",
                shell: "/bin/zsh", command: "cat", createdAt: "2026-05-12T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-owner-first-responder", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-12T00:00:01Z"), paths: paths)

        let controller = makeGhosttyController(sessionID: "session-owner-first-responder", paths: paths)
        let window = makeHostWindow(for: controller)
        controller.showEmbedded(focus: true)

        XCTAssertEqual(controller.view.window, window)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: ghostty-mirror")
        XCTAssertFalse(controller.debugFirstResponderTargetsInputField)
        XCTAssertFalse(controller.debugFirstResponderTargetsOutputView)
    }

    @MainActor func testGhosttyOwnerRoutesCopyAndPasteThroughSessionHostActions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-copy-paste", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-copy-paste", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot()
        var pasteCalls = 0
        let controller = makeGhosttyController(
            sessionID: "session-copy-paste", paths: paths, host: host,
            pasteClipboardAction: {
                pasteCalls += 1
                return true
            })

        controller.copy(nil)
        controller.paste(nil)
        controller.selectAll(nil)

        XCTAssertEqual(host.copySelectionCallCount, 1)
        XCTAssertEqual(host.selectAllCallCount, 1)
        XCTAssertEqual(pasteCalls, 1)
        XCTAssertTrue(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.copy(_:)))))
        XCTAssertTrue(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.paste(_:)))))
        XCTAssertTrue(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.selectAll(_:)))))
    }

    @MainActor func testGhosttyOwnerCommandVPastesImageBeforeTextPaste() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = TerminalPasteboardImage(fileExtension: "png", imageData: try imageData(type: .png))

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-image-command-v", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-image-command-v", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        var pastedImages: [TerminalPasteboardImage] = []
        var textPasteCalls = 0
        let pastedImage = expectation(description: "image pasted")
        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        let controller = makeGhosttyController(
            sessionID: "session-image-command-v", paths: paths, host: host,
            pasteClipboardAction: {
                textPasteCalls += 1
                return true
            },
            pasteImageAction: { image in
                pastedImages.append(image)
                pastedImage.fulfill()
                return TerminalControlResponse(ok: true, message: "Pasted image path.")
            }, pasteboardImageReadAction: { .image(image) })

        controller.paste(nil)
        await fulfillment(of: [pastedImage], timeout: 1)

        XCTAssertEqual(pastedImages.count, 1)
        XCTAssertEqual(pastedImages.first?.fileExtension, "png")
        XCTAssertEqual(textPasteCalls, 0)
        XCTAssertFalse(host.pastedClipboard)
    }

    @MainActor func testGhosttyOwnerCommandKeyEquivalentsDispatchEditAndFindActions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-command-edit", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-command-edit", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        let controller = makeGhosttyController(sessionID: "session-command-edit", paths: paths, host: host)
        controller.showEmbedded(focus: true)

        XCTAssertTrue(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_V, characters: "v")))
        XCTAssertTrue(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_C, characters: "c")))
        XCTAssertTrue(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_A, characters: "a")))
        XCTAssertTrue(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_F, characters: "f")))
        XCTAssertTrue(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_E, characters: "e")))
        XCTAssertTrue(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_G, characters: "g")))
        XCTAssertTrue(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_G, characters: "G", modifiers: [.command, .shift])))

        XCTAssertEqual(host.copySelectionCallCount, 1)
        XCTAssertEqual(host.selectAllCallCount, 1)
        XCTAssertEqual(host.recordedBindingActions, ["start_search", "search_selection", "navigate_search:next", "navigate_search:previous"])
        XCTAssertTrue(host.pastedClipboard)
    }

    /// Terminal zoom is a client-side display setting, so the keys work in a pane that owns nothing:
    /// a viewer watching another client's session, showing the plain-text fallback rather than an
    /// owner surface, still zooms. Every other Command shortcut stays refused there.
    @MainActor func testTerminalZoomKeysWorkInAViewerPaneShowingTheTextFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        let controller = makeGhosttyController(sessionID: "session-zoom-viewer", paths: paths, preferredAttachmentMode: .viewer)
        var commands: [TerminalTextZoomCommand] = []
        controller.terminalTextZoomAction = { commands.append($0) }

        XCTAssertEqual(controller.visibleRenderer, .textView)
        XCTAssertTrue(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_Equal, characters: "=")))
        XCTAssertTrue(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_Equal, characters: "+", modifiers: [.command, .shift])))
        XCTAssertTrue(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_Minus, characters: "-")))
        XCTAssertFalse(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_0, characters: "0")))
        XCTAssertFalse(controller.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_C, characters: "c")))

        XCTAssertEqual(commands, [.zoomIn, .zoomIn, .zoomOut])
    }

    /// An applied size reaches both renderers a pane can present: the plain-text fallback's font and
    /// the live Ghostty surface. A host resolved after the size was applied is caught up on it, which
    /// is what keeps a rebuilt surface from reverting to the config baseline.
    @MainActor func testAppliedTerminalTextSizeReachesFallbackTextAndTheGhosttyHost() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-zoom-apply", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-zoom-apply", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        let controller = makeGhosttyController(sessionID: "session-zoom-apply", paths: paths, host: host)

        let zoomed = TerminalTextSize.default.applying(.zoomIn).applying(.zoomIn)
        controller.applyTerminalTextSize(zoomed)
        XCTAssertEqual(controller.outputView.font?.pointSize, CGFloat(zoomed.points))

        controller.showEmbedded(focus: true)
        XCTAssertEqual(host.appliedTerminalTextSizes.last, zoomed)
    }

    @MainActor func testGhosttyOwnerControlVPastesImageAndConsumesTerminalKey() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = TerminalPasteboardImage(fileExtension: "png", imageData: try imageData(type: .png))

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-control-v-image", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-control-v-image", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        var pastedImages: [TerminalPasteboardImage] = []
        let pastedImage = expectation(description: "image pasted")
        let controller = makeGhosttyController(
            sessionID: "session-control-v-image", paths: paths, host: host,
            pasteImageAction: { image in
                pastedImages.append(image)
                pastedImage.fulfill()
                return TerminalControlResponse(ok: true, message: "Pasted image path.")
            }, pasteboardImageReadAction: { .image(image) })
        controller.showEmbedded(focus: true)
        let event = try keyEvent(keyCode: kVK_ANSI_V, characters: "\u{16}", modifiers: .control, charactersIgnoringModifiers: "v")

        XCTAssertTrue(controller.handleKeyEvent(event))
        await fulfillment(of: [pastedImage], timeout: 1)

        XCTAssertEqual(pastedImages.count, 1)
        XCTAssertTrue(host.handledKeySpecifiers.isEmpty)
    }

    @MainActor func testGhosttyOwnerControlVWithoutImageReachesTerminalInput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-control-v-text", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-control-v-text", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        var pastedImages: [TerminalPasteboardImage] = []
        let controller = makeGhosttyController(
            sessionID: "session-control-v-text", paths: paths, host: host,
            pasteImageAction: { image in
                pastedImages.append(image)
                return TerminalControlResponse(ok: true, message: "Pasted image path.")
            }, pasteboardImageReadAction: { .noImage })
        controller.showEmbedded(focus: true)
        let event = try keyEvent(keyCode: kVK_ANSI_V, characters: "\u{16}", modifiers: .control, charactersIgnoringModifiers: "v")

        XCTAssertTrue(controller.handleKeyEvent(event))

        XCTAssertTrue(pastedImages.isEmpty)
        XCTAssertEqual(host.handledKeySpecifiers, ["ctrl+v"])
    }

    @MainActor func testGhosttyOwnerControlCRemainsTerminalInput() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-control-c", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-control-c", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        let controller = makeGhosttyController(sessionID: "session-control-c", paths: paths, host: host)
        controller.showEmbedded(focus: true)
        let event = try keyEvent(keyCode: kVK_ANSI_C, characters: "\u{3}", modifiers: .control, charactersIgnoringModifiers: "c")

        XCTAssertFalse(controller.handleCommandKeyEquivalent(event))
        XCTAssertTrue(controller.handleKeyEvent(event))

        XCTAssertTrue(host.recordedBindingActions.isEmpty)
        XCTAssertEqual(host.handledKeySpecifiers, ["ctrl+c"])
    }

    @MainActor func testGhosttyOwnerEscDismissesSearchWithoutSendingTerminalKey() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-search-esc", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-search-esc", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        host.searchDebugState = .init(isVisible: true, query: "needle", total: nil, selected: nil)
        let controller = makeGhosttyController(sessionID: "session-search-esc", paths: paths, host: host)
        controller.showEmbedded(focus: true)
        let event = try keyEvent(keyCode: kVK_Escape, characters: "\u{1b}", modifiers: [])

        XCTAssertTrue(controller.handleKeyEvent(event))

        XCTAssertEqual(host.recordedBindingActions, ["end_search"])
        XCTAssertEqual(host.debugSearchState.isVisible, false)
    }

    @MainActor func testGhosttyOwnerDoesNotForwardSearchFieldTypingToTerminal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-search-field-typing", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-search-field-typing", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        host.searchDebugState = .init(isVisible: true, query: "", total: nil, selected: nil)
        let controller = makeGhosttyController(sessionID: "session-search-field-typing", paths: paths, host: host)
        let window = makeHostWindow(for: controller)
        controller.showEmbedded(focus: true)
        let fieldEditor = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        fieldEditor.isFieldEditor = true
        window.contentView?.addSubview(fieldEditor)
        XCTAssertTrue(window.makeFirstResponder(fieldEditor))

        let typeEvent = try keyEvent(keyCode: kVK_ANSI_Z, characters: "z", modifiers: [])
        XCTAssertFalse(controller.handleKeyEvent(typeEvent))

        XCTAssertEqual(host.handleKeyEventCallCount, 0)
        XCTAssertTrue(host.recordedBindingActions.isEmpty)
        XCTAssertTrue(host.debugSearchState.isVisible)

        let escapeEvent = try keyEvent(keyCode: kVK_Escape, characters: "\u{1b}", modifiers: [])
        XCTAssertTrue(controller.handleKeyEvent(escapeEvent))

        XCTAssertEqual(host.handleKeyEventCallCount, 0)
        XCTAssertEqual(host.recordedBindingActions, ["end_search"])
        XCTAssertEqual(host.debugSearchState.isVisible, false)
    }

    @MainActor func testGhosttyOwnerEscAndHideFindDismissSearchAfterExit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-search-esc-exited", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-search-esc-exited", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .exited,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot(text: "owner")
        host.searchDebugState = .init(isVisible: true, query: "needle", total: nil, selected: nil)
        let controller = makeGhosttyController(sessionID: "session-search-esc-exited", paths: paths, host: host)
        controller.showEmbedded(focus: true)

        XCTAssertTrue(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(TerminalSessionPaneViewController.hideFind(_:)))))
        XCTAssertFalse(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(TerminalSessionPaneViewController.find(_:)))))

        let event = try keyEvent(keyCode: kVK_Escape, characters: "\u{1b}", modifiers: [])
        XCTAssertTrue(controller.handleKeyEvent(event))

        XCTAssertEqual(host.recordedBindingActions, ["end_search"])
        XCTAssertEqual(host.debugSearchState.isVisible, false)

        host.searchDebugState = .init(isVisible: true, query: "needle", total: nil, selected: nil)
        host.recordedBindingActions.removeAll()

        controller.hideFind(nil)

        XCTAssertEqual(host.recordedBindingActions, ["end_search"])
        XCTAssertEqual(host.debugSearchState.isVisible, false)
    }

    @MainActor func testGhosttyViewerDisablesActionsAndExitedOwnerKeepsReadOnlyShortcuts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let viewerPaths = TerminalSessionPaths(rootDirectory: root.appendingPathComponent("viewer").path)
        try FileManager.default.createDirectory(atPath: viewerPaths.rootDirectory, withIntermediateDirectories: true)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-viewer-disabled", backend: .ghosttyEmbedded, title: "viewer", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: viewerPaths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-viewer-disabled", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: viewerPaths)
        let owner = TerminalClient(id: "owner-client", kind: .local, identity: .init(label: "Owner"), connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-viewer-disabled", client: owner, mode: .owner, paths: viewerPaths, attachedAt: "2026-05-09T00:00:00Z")
        let viewerHost = FakeGhosttySessionHost()
        viewerHost.hasSurface = false
        let viewer = makeGhosttyController(
            sessionID: "session-viewer-disabled", paths: viewerPaths, preferredAttachmentMode: .viewer, host: viewerHost,
            attachClientAction: { _, _ in }, detachClientAction: { _ in })

        XCTAssertFalse(viewer.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.paste(_:)))))
        XCTAssertFalse(viewer.validateUserInterfaceItem(ValidatedItem(action: #selector(TerminalSessionPaneViewController.find(_:)))))
        XCTAssertFalse(viewer.validateUserInterfaceItem(ValidatedItem(action: #selector(TerminalSessionPaneViewController.useSelectionForFind(_:)))))

        let exitedPaths = TerminalSessionPaths(rootDirectory: root.appendingPathComponent("exited").path)
        try FileManager.default.createDirectory(atPath: exitedPaths.rootDirectory, withIntermediateDirectories: true)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-exited-disabled", backend: .ghosttyEmbedded, title: "exited", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: exitedPaths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-exited-disabled", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .exited,
                updatedAt: "2026-05-09T00:00:01Z"), paths: exitedPaths)
        let exitedHost = FakeGhosttySessionHost()
        exitedHost.snapshotValue = ghosttySnapshot(text: "owner")
        let exited = makeGhosttyController(sessionID: "session-exited-disabled", paths: exitedPaths, host: exitedHost)
        exited.showEmbedded(focus: true)

        XCTAssertTrue(exited.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.copy(_:)))))
        XCTAssertTrue(exited.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.selectAll(_:)))))
        XCTAssertFalse(exited.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.paste(_:)))))
        XCTAssertFalse(exited.validateUserInterfaceItem(ValidatedItem(action: #selector(TerminalSessionPaneViewController.find(_:)))))
        XCTAssertFalse(exited.validateUserInterfaceItem(ValidatedItem(action: #selector(TerminalSessionPaneViewController.findNext(_:)))))

        XCTAssertTrue(exited.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_C, characters: "c")))
        XCTAssertTrue(exited.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_A, characters: "a")))
        XCTAssertFalse(exited.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_V, characters: "v")))
        XCTAssertFalse(exited.handleCommandKeyEquivalent(try keyEvent(keyCode: kVK_ANSI_F, characters: "f")))
        XCTAssertEqual(exitedHost.copySelectionCallCount, 1)
        XCTAssertEqual(exitedHost.selectAllCallCount, 1)
        XCTAssertEqual(exitedHost.recordedBindingActions, [])
    }

    @MainActor func testGhosttyOwnerPasteIsDisabledWhenSessionIsNotRunning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-copy-paste-exited", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-copy-paste-exited", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .exited,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        var pasteCalls = 0
        let controller = makeGhosttyController(
            sessionID: "session-copy-paste-exited", paths: paths,
            pasteClipboardAction: {
                pasteCalls += 1
                return true
            })

        controller.paste(nil)

        XCTAssertEqual(pasteCalls, 0)
        XCTAssertFalse(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.paste(_:)))))
        XCTAssertEqual(controller.debugInputStatus, "Session is not running.")
    }

    @MainActor func testGhosttyOwnerResyncsFocusAcrossAppActivationTransitions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-focus", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-focus", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-09T00:00:01Z"
            ), paths: paths)

        var focusWindowCalls = 0
        var focusedStates: [Bool] = []
        let controller = makeGhosttyController(
            sessionID: "session-focus", paths: paths, ownerWindowFocusAction: { _ in focusWindowCalls += 1 },
            ownerSurfaceFocusAction: { focused in focusedStates.append(focused) })

        controller.showEmbedded(focus: true)
        XCTAssertGreaterThan(focusWindowCalls, 0)

        // App activation transitions resync the owner surface focus without asking the
        // host to bring any window forward.
        let focusWindowCallsBeforeAppTransitions = focusWindowCalls
        let focusedStateCountBeforeAppTransitions = focusedStates.count
        controller.debugSimulateApplicationDidBecomeActive()
        controller.debugSimulateApplicationDidResignActive()

        XCTAssertEqual(focusWindowCalls, focusWindowCallsBeforeAppTransitions)
        XCTAssertGreaterThanOrEqual(focusedStates.count, focusedStateCountBeforeAppTransitions + 2)
        XCTAssertEqual(focusedStates.last, false)
    }

    @MainActor func testFocusEmbeddedTerminalInputReassertsOwnerSurfaceFocus() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-focus-window", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-focus-window", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        var focusWindowCalls = 0
        var focusedStates: [Bool] = []
        let controller = makeGhosttyController(
            sessionID: "session-focus-window", paths: paths, ownerWindowFocusAction: { _ in focusWindowCalls += 1 },
            ownerSurfaceFocusAction: { focused in focusedStates.append(focused) })

        let initialWindowFocusCalls = focusWindowCalls
        let initialFocusedStateCount = focusedStates.count
        controller.focusEmbeddedTerminalInput()

        XCTAssertGreaterThan(focusWindowCalls, initialWindowFocusCalls)
        XCTAssertGreaterThan(focusedStates.count, initialFocusedStateCount)
    }

    @MainActor func testFocusEmbeddedTerminalInputDoesNotReattachExistingOwnerSurface() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-focus-fast-path", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-focus-fast-path", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot(text: "owner")
        let controller = makeGhosttyController(sessionID: "session-focus-fast-path", paths: paths, host: fakeHost)

        controller.showEmbedded(focus: true)
        let attachCountAfterShow = fakeHost.attachCount

        controller.focusEmbeddedTerminalInput()

        XCTAssertEqual(fakeHost.attachCount, attachCountAfterShow)
        XCTAssertGreaterThan(fakeHost.focusWindowCount, 0)
    }

    @MainActor func testShowEmbeddedRefreshesStaleViewerTitle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-focus-title-refresh", backend: .ghosttyEmbedded, title: "frontend", workingDirectory: "/tmp/work",
                shell: "/bin/zsh", command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-focus-title-refresh", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot(text: "owner")
        let ownerController = makeGhosttyController(sessionID: "session-focus-title-refresh", paths: paths, host: fakeHost)
        let viewerController = makeGhosttyController(
            sessionID: "session-focus-title-refresh", paths: paths, preferredAttachmentMode: .viewer, host: fakeHost, attachClientAction: { _, _ in },
            detachClientAction: { _ in })

        let owner = TerminalClient(
            id: ownerController.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        let viewer = TerminalClient(
            id: viewerController.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-09T00:00:01Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-focus-title-refresh", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-focus-title-refresh", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-09T00:00:01Z")

        ownerController.showEmbedded(focus: true)
        viewerController.showEmbedded(focus: true)

        try TerminalSessionPersistence.transferOwnership(
            sessionID: "session-focus-title-refresh", newOwnerClientID: viewer.id, paths: paths, transferredAt: "2026-05-09T00:00:02Z")
        ownerController.debugForceRefresh()
        XCTAssertEqual(ownerController.displayTitle, "ghostty")

        try TerminalSessionPersistence.transferOwnership(
            sessionID: "session-focus-title-refresh", newOwnerClientID: owner.id, paths: paths, transferredAt: "2026-05-09T00:00:03Z")
        ownerController.showEmbedded(focus: true)

        XCTAssertEqual(ownerController.displayTitle, "ghostty")
    }

    @MainActor func testGhosttyOwnerMetadataRefreshCanSkipLiveAttachUntilShow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-show-focus", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-12T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-show-focus", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-12T00:00:01Z"), paths: paths)

        var focusVisibilityStates: [Bool] = []
        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot()
        let controller = makeGhosttyController(
            sessionID: "session-show-focus", paths: paths, host: host, performInitialRefresh: false,
            ownerWindowFocusAction: { window in focusVisibilityStates.append(window?.isVisible == true) })

        controller.debugForceRefreshSkippingOwnerAttach()

        // A metadata-only refresh must not mount the live owner surface and must never
        // ask the host to focus a visible window before the pane is shown.
        XCTAssertEqual(host.attachCount, 0)
        XCTAssertFalse(focusVisibilityStates.contains(true))
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: ghostty-mirror")

        controller.showEmbedded(focus: true)
        await controller.debugAwaitPendingClientControl()

        XCTAssertGreaterThan(host.attachCount, 0)
        XCTAssertEqual(host.attachedModes.last, .owner)
    }

    @MainActor func testGhosttyOwnerScrollRequestsSurfaceRefresh() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-scroll-refresh", backend: .ghosttyEmbedded, title: "owner", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "printf 'one\\ntwo\\nthree\\n'", createdAt: "2026-05-12T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-scroll-refresh", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-12T00:00:01Z"), paths: paths)

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot()
        let controller = makeGhosttyController(sessionID: "session-scroll-refresh", paths: paths, host: fakeHost)
        controller.showEmbedded(focus: true)
        let initialRefreshCount = controller.debugGhosttySurfaceRefreshRequestCount

        XCTAssertTrue(controller.debugSendGhosttyScroll(vertical: 24))
        XCTAssertGreaterThan(controller.debugGhosttySurfaceRefreshRequestCount, initialRefreshCount)
    }

    /// An owner pane whose renderer host has not attached yet (no live frame) is exactly State A from
    /// the pane-blank-after-handoff redesign: it is still the owner and still accepts input normally
    /// (`resolveVisibleRenderer` resolves it straight to `.ghosttyOwner`, never the takeover screen), so
    /// a paste attempt here is not blocked with a "take over ownership" message — it just fails silently
    /// (a beep, no status text) because there is no real renderer host in this unit-test environment to
    /// carry it. Misclassifying this owner-with-no-surface pane as the same "another client owns this"
    /// screen a genuine viewer sees would disable paste and show an ownership-nagging status message
    /// instead.
    @MainActor func testGhosttyOwnerPaneAllowsPasteAttemptEvenBeforeRendererIsReady() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-fallback", title: "fallback", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: "session-fallback", servicePID: 1, childPID: 2, state: .running, updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-fallback", paths: paths, stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths),
            attachClientAction: persistenceBackedAttachAction(paths), detachClientAction: persistenceBackedDetachAction(paths))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("owner-status-paste-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        controller.pasteboardOverrideForTesting = pasteboard
        pasteboard.clearContents()
        pasteboard.setString("paste-from-test", forType: .string)

        XCTAssertEqual(controller.visibleRenderer, .ghosttyOwner)
        controller.paste(nil)

        XCTAssertEqual(controller.debugInputFieldValue, "")
        XCTAssertEqual(controller.debugInputStatus, "")
        XCTAssertTrue(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.copy(_:)))))
        XCTAssertTrue(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.paste(_:)))))
        XCTAssertTrue(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.selectAll(_:)))))
    }

    @MainActor func testFallbackTranscriptCopyStaysEnabledAfterExit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-fallback-exited", backend: .ghosttyEmbedded, title: "fallback", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-fallback-exited", backend: .ghosttyEmbedded, servicePID: 1, childPID: 2, state: .exited,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.hasSurface = false
        host.snapshotValue = ghosttySnapshot(text: "final transcript")
        host.snapshotTextValue = "final transcript"
        let controller = makeGhosttyController(sessionID: "session-fallback-exited", paths: paths, host: host)
        controller.showEmbedded(focus: true)

        XCTAssertEqual(controller.debugRendererSummary, "Renderer: final Ghostty render")
        XCTAssertEqual(normalizedRenderedOutput(controller.debugRenderedOutput), "final transcript")
        XCTAssertTrue(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.copy(_:)))))
        XCTAssertTrue(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.selectAll(_:)))))
        XCTAssertFalse(controller.validateUserInterfaceItem(ValidatedItem(action: #selector(NSText.paste(_:)))))
    }

    @MainActor func testFallbackTranscriptDisablesSmartTextEditingFeatures() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-transcript-config", title: "transcript", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: "session-transcript-config", servicePID: 1, childPID: 2, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-transcript-config", paths: paths, stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths),
            attachClientAction: persistenceBackedAttachAction(paths), detachClientAction: persistenceBackedDetachAction(paths))

        XCTAssertTrue(controller.debugOutputDisablesSmartSubstitutions)
    }

    @MainActor func testGhosttyViewerShowPrefersTakeoverShellWhenNotOwner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-viewer-focus", backend: .ghosttyEmbedded, title: "viewer-focus", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "npm run dev", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-viewer-focus", backend: .ghosttyEmbedded, servicePID: 1, childPID: 4321, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot(text: "viewer")
        let controller = makeGhosttyController(
            sessionID: "session-viewer-focus", paths: paths, preferredAttachmentMode: .viewer, host: fakeHost, attachClientAction: { _, _ in },
            detachClientAction: { _ in })
        let window = makeHostWindow(for: controller)
        controller.showEmbedded(focus: true)
        window.layoutIfNeeded()

        XCTAssertFalse(controller.debugShowsTerminalSurface)
        XCTAssertTrue(controller.debugShowsTakeoverButton)
        XCTAssertFalse(controller.debugFirstResponderTargetsOutputView)
        XCTAssertFalse(controller.debugFirstResponderTargetsInputField)
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: takeover status")
        XCTAssertGreaterThan(controller.debugTakeoverContainerWidth, 120)
    }

    @MainActor func testCloseEmbeddedInvokesCleanupCallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cleanup = expectation(description: "cleanup callback")
        var closedSessionID: String?
        var closedClientID: String?
        var closedForTermination: Bool?
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-5", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: persistenceBackedAttachAction(.init(rootDirectory: root.path)),
            detachClientAction: persistenceBackedDetachAction(.init(rootDirectory: root.path)),
            onWindowClose: { sessionID, clientID, isTerminating in
                closedSessionID = sessionID
                closedClientID = clientID
                closedForTermination = isTerminating
                cleanup.fulfill()
            })

        let expectedClientID = controller.clientID
        controller.closeEmbedded()

        wait(for: [cleanup], timeout: 1)
        XCTAssertEqual(closedSessionID, "session-5")
        XCTAssertEqual(closedClientID, expectedClientID)
        XCTAssertEqual(closedForTermination, false)
    }

    @MainActor func testCloseEmbeddedCallbackMarksSessionTerminationClose() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var closedForTermination: Bool?
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-termination-close", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: persistenceBackedAttachAction(.init(rootDirectory: root.path)),
            detachClientAction: persistenceBackedDetachAction(.init(rootDirectory: root.path)),
            onWindowClose: { _, _, isTerminating in closedForTermination = isTerminating })

        controller.closeEmbedded(sessionIsTerminating: true)
        if closedForTermination == nil { controller.closeEmbedded() }

        XCTAssertEqual(closedForTermination, true)
    }

    /// `closeEmbedded` guards its body with `guard !didCloseWindow else { return }`. A second call on an
    /// already-closed pane (e.g. a duplicate teardown from two owners of the same lifecycle event) must be a
    /// total no-op: no repeat detach send, no repeat close-hook invocation.
    @MainActor func testCloseEmbeddedIsIdempotent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = ClientCapture()
        var closeCallCount = 0
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-idempotent-close", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { client, _ in capture.attachedClientID = client.id },
            detachClientAction: { clientID in capture.detachedClientID = clientID }, onWindowClose: { _, _, _ in closeCallCount += 1 })

        controller.showEmbedded(focus: false)
        await controller.debugAwaitPendingClientControl()
        XCTAssertNotNil(capture.attachedClientID)

        capture.detachedClientID = nil
        controller.closeEmbedded()
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(closeCallCount, 1)
        XCTAssertEqual(capture.detachedClientID, controller.clientID)
        XCTAssertTrue(controller.debugDidCloseWindow)

        capture.detachedClientID = nil
        controller.closeEmbedded()
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(closeCallCount, 1, "a second close on an already-closed pane must not re-fire the close hook")
        XCTAssertNil(capture.detachedClientID, "a second close must not re-send a detach")
    }

    /// `showEmbedded` resets `didCloseWindow = false` unconditionally on entry, so a pane the app closed and
    /// then re-shows (switching back to a dismissed tab) must come back to life: attach again, and be closable
    /// again rather than staying latched from the earlier close.
    @MainActor func testShowEmbeddedAfterCloseResetsDidCloseWindowAndReattaches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let capture = ClientCapture()
        let controller = TerminalSessionPaneViewController(
            sessionID: "session-close-reshow", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: { client, mode in capture.attachedModes.append(mode) },
            detachClientAction: { clientID in capture.detachedClientID = clientID }, onWindowClose: { _, _, _ in })

        controller.showEmbedded(focus: false)
        await controller.debugAwaitPendingClientControl()
        XCTAssertEqual(capture.attachedModes, [.owner])

        controller.closeEmbedded()
        await controller.debugAwaitPendingClientControl()
        XCTAssertTrue(controller.debugDidCloseWindow)
        XCTAssertEqual(capture.detachedClientID, controller.clientID)

        capture.detachedClientID = nil
        controller.showEmbedded(focus: false)
        await controller.debugAwaitPendingClientControl()
        XCTAssertFalse(controller.debugDidCloseWindow, "re-showing a closed pane must clear the close latch")
        XCTAssertEqual(capture.attachedModes, [.owner, .owner], "re-showing a closed pane must attach the client again")

        controller.closeEmbedded()
        await controller.debugAwaitPendingClientControl()
        XCTAssertTrue(controller.debugDidCloseWindow)
        XCTAssertEqual(capture.detachedClientID, controller.clientID, "the revived pane must detach again on its second close")
    }

    @MainActor func testGhosttyControllersRefreshOwnershipAfterTakeover() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-6", backend: .ghosttyEmbedded, title: "frontend", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "npm run dev", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-6", backend: .ghosttyEmbedded, servicePID: 1, childPID: 4321, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot(text: "owner")
        fakeHost.effectiveTitle = "frontend"
        let ownerController = makeGhosttyController(sessionID: "session-6", paths: paths, host: fakeHost)
        let viewerController = makeGhosttyController(
            sessionID: "session-6", paths: paths, preferredAttachmentMode: .viewer, host: fakeHost, attachClientAction: { _, _ in },
            detachClientAction: { _ in })

        let owner = TerminalClient(
            id: ownerController.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        let viewer = TerminalClient(
            id: viewerController.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-09T00:00:01Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-6", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-6", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-09T00:00:01Z")

        ownerController.debugForceRefresh()
        viewerController.debugForceRefresh()
        XCTAssertEqual(ownerController.displayTitle, "frontend")
        XCTAssertEqual(ownerController.debugRendererSummary, "Renderer: ghostty-mirror")
        XCTAssertFalse(ownerController.debugShowsTakeoverButton)
        XCTAssertEqual(viewerController.displayTitle, "frontend")
        XCTAssertEqual(viewerController.debugRendererSummary, "Renderer: takeover status")
        XCTAssertTrue(viewerController.debugShowsTakeoverButton)
        XCTAssertFalse(viewerController.debugShowsTerminalSurface)

        try TerminalSessionPersistence.transferOwnership(
            sessionID: "session-6", newOwnerClientID: viewer.id, paths: paths, transferredAt: "2026-05-09T00:00:02Z")

        ownerController.debugForceRefresh()
        viewerController.debugForceRefresh()

        XCTAssertEqual(ownerController.displayTitle, "frontend")
        XCTAssertEqual(ownerController.debugRendererSummary, "Renderer: takeover status")
        XCTAssertTrue(ownerController.debugShowsTakeoverButton)
        XCTAssertFalse(ownerController.debugShowsTerminalSurface)
        XCTAssertEqual(viewerController.displayTitle, "frontend")
        XCTAssertEqual(viewerController.debugRendererSummary, "Renderer: ghostty-mirror")
        XCTAssertFalse(viewerController.debugShowsTakeoverButton)

        try TerminalSessionPersistence.transferOwnership(
            sessionID: "session-6", newOwnerClientID: owner.id, paths: paths, transferredAt: "2026-05-09T00:00:03Z")

        ownerController.debugForceRefresh()
        viewerController.debugForceRefresh()

        XCTAssertEqual(ownerController.displayTitle, "frontend")
        XCTAssertEqual(ownerController.debugRendererSummary, "Renderer: ghostty-mirror")
        XCTAssertFalse(ownerController.debugShowsTakeoverButton)
        XCTAssertEqual(viewerController.displayTitle, "frontend")
        XCTAssertEqual(viewerController.debugRendererSummary, "Renderer: takeover status")
        XCTAssertTrue(viewerController.debugShowsTakeoverButton)
        XCTAssertFalse(viewerController.debugShowsTerminalSurface)
    }

    @MainActor func testGhosttyControllersRefreshOwnershipAfterAttachmentChangeNotification() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-notify", backend: .ghosttyEmbedded, title: "backend", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "uv run api", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-notify", backend: .ghosttyEmbedded, servicePID: 1, childPID: 9876, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot(text: "notify")
        fakeHost.effectiveTitle = "backend"
        let ownerController = makeGhosttyController(sessionID: "session-notify", paths: paths, host: fakeHost)
        let viewerController = makeGhosttyController(
            sessionID: "session-notify", paths: paths, preferredAttachmentMode: .viewer, host: fakeHost, attachClientAction: { _, _ in },
            detachClientAction: { _ in })

        // Both controllers attach on their initial refresh; letting those sends land first keeps a late
        // one from re-owning the session underneath the ownership this test drives.
        await ownerController.debugAwaitPendingClientControl()
        await viewerController.debugAwaitPendingClientControl()

        let owner = TerminalClient(
            id: ownerController.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        let viewer = TerminalClient(
            id: viewerController.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-09T00:00:01Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-notify", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-notify", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-09T00:00:01Z")

        ownerController.debugForceRefresh()
        viewerController.debugForceRefresh()
        XCTAssertEqual(ownerController.debugRendererSummary, "Renderer: ghostty-mirror")
        XCTAssertEqual(viewerController.debugRendererSummary, "Renderer: takeover status")

        try TerminalSessionPersistence.transferOwnership(
            sessionID: "session-notify", newOwnerClientID: viewer.id, paths: paths, transferredAt: "2026-05-09T00:00:02Z")

        ownerController.debugSimulateAttachmentStateDidChange()
        viewerController.debugSimulateAttachmentStateDidChange()
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(ownerController.debugRendererSummary, "Renderer: takeover status")
        XCTAssertEqual(viewerController.debugRendererSummary, "Renderer: ghostty-mirror")
        XCTAssertTrue(ownerController.debugShowsTakeoverButton)
        XCTAssertFalse(viewerController.debugShowsTakeoverButton)
    }

    @MainActor func testGhosttyOwnerRefreshesTitleAndWorkingDirectoryImmediatelyFromSessionMetadataNotification() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let initialWorkingDirectory = root.appendingPathComponent("work", isDirectory: true)
        let updatedWorkingDirectory = root.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: initialWorkingDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: updatedWorkingDirectory, withIntermediateDirectories: true)

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-metadata", backend: .ghosttyEmbedded, title: "backend", workingDirectory: initialWorkingDirectory.path,
                shell: "/bin/zsh", command: "uv run api", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-metadata", backend: .ghosttyEmbedded, servicePID: 1, childPID: 9876, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot()
        fakeHost.effectiveTitle = "backend"
        fakeHost.effectiveWorkingDirectory = initialWorkingDirectory.path
        let controller = makeGhosttyController(sessionID: "session-metadata", paths: paths, host: fakeHost)
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-metadata", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")

        controller.debugForceRefresh()
        XCTAssertEqual(controller.displayTitle, "backend")
        XCTAssertEqual(controller.representedWorkingDirectoryURL?.path, initialWorkingDirectory.path)
        XCTAssertTrue(controller.debugSummary.contains("work"))

        fakeHost.effectiveTitle = "live api"
        fakeHost.effectiveWorkingDirectory = updatedWorkingDirectory.path
        controller.debugSimulateSessionMetadataDidChange()

        XCTAssertEqual(controller.displayTitle, "live api")
        XCTAssertEqual(controller.representedWorkingDirectoryURL?.path, updatedWorkingDirectory.path)
        XCTAssertTrue(controller.debugSummary.contains("runtime"))
    }

    @MainActor func testGhosttyOwnerRefreshesRuntimeStateImmediatelyFromRuntimeStateNotification() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-runtime", backend: .ghosttyEmbedded, title: "backend", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "uv run api", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-runtime", backend: .ghosttyEmbedded, servicePID: 1, childPID: 1111, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let controller = TerminalSessionPaneViewController(
            sessionID: "session-runtime", paths: paths, stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: paths),
            attachClientAction: persistenceBackedAttachAction(paths), detachClientAction: persistenceBackedDetachAction(paths))
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-runtime", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")

        controller.debugForceRefresh()
        XCTAssertTrue(controller.debugState.hasPrefix("state: running"))

        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-runtime", backend: .ghosttyEmbedded, servicePID: 1, childPID: 2222, state: .running,
                updatedAt: "2026-05-09T00:00:02Z"), paths: paths)

        controller.debugSimulateRuntimeStateDidChange()

        XCTAssertEqual(controller.debugState, "state: running    child: 2222")
    }

    /// A `session_metadata` state-stream payload must cause at most one `refreshNow()`, not two: if
    /// `TerminalRemoteSessionStateNotificationRouting` fanned this reason out to both
    /// `.spacesTerminalSessionMetadataDidChange` and `.spacesTerminalRuntimeStateDidChange`, and this
    /// pane observes both with the identical unconditional refresh, one title rewrite from a coding
    /// agent (which can happen many times a second) would run the full refresh twice. Posts through the real
    /// routing table (`postStateStreamNotifications`), not the individual `debugSimulate*` hooks, so the
    /// assertion exercises the fan-out itself rather than one notification in isolation.
    @MainActor func testSessionMetadataStateStreamPayloadCausesExactlyOneRefresh() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-metadata-refresh-count"
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "backend", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "uv run api", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 1111, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot()
        fakeHost.effectiveTitle = "backend"
        fakeHost.effectiveWorkingDirectory = "/tmp/work"
        let controller = makeGhosttyController(sessionID: sessionID, paths: paths, host: fakeHost)
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")

        controller.debugForceRefresh()
        let refreshCountBeforeMetadataChange = controller.debugRefreshNowCallCountForTesting

        fakeHost.effectiveTitle = "streaming agent output"
        postStateStreamNotifications(reason: TerminalRemoteSessionStateReason.sessionMetadata.rawValue, sessionID: sessionID)

        XCTAssertEqual(controller.displayTitle, "streaming agent output", "the single refresh must still have picked up the new title")
        XCTAssertEqual(
            controller.debugRefreshNowCallCountForTesting, refreshCountBeforeMetadataChange + 1,
            "one session_metadata payload must cause exactly one refreshNow(), not one per routed notification")
    }

    /// Posts the local notifications a state-stream payload with `reason` fans out to.
    @MainActor private func postStateStreamNotifications(reason: String, sessionID: String) {
        for name in TerminalRemoteSessionStateNotificationRouting.notifications(forReason: reason) {
            TerminalSessionNotification.post(name, sessionID: sessionID)
        }
    }

    /// Reasons the daemon broadcasts for screen content, at interaction frequency.
    private static let screenContentStateReasons = [
        TerminalRemoteSessionStateReason.output.rawValue, TerminalRemoteSessionStateReason.input.rawValue,
        TerminalRemoteSessionStateReason.inputOutput.rawValue, TerminalRemoteSessionStateReason.stateChange.rawValue,
        TerminalRemoteSessionStateReason.scroll.rawValue, TerminalRemoteSessionStateReason.clearScreen.rawValue,
        TerminalRemoteSessionStateReason.resize.rawValue,
    ]

    /// A pane showing a live Ghostty mirror has already painted whatever a screen-content payload
    /// describes, so those payloads must not re-derive the pane's state — only a state-shaped
    /// reason does. Typing, scrolling, and resizing all emit the screen-content reasons.
    @MainActor func testLiveGhosttyMirrorPaneSkipsRefreshForScreenContentStateReasons() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-screen-content-live"
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "mirror", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 1111, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)

        let controller = makeGhosttyController(sessionID: sessionID, paths: paths)
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        controller.debugForceRefresh()
        XCTAssertEqual(controller.visibleRenderer, .ghosttyOwner)
        XCTAssertEqual(controller.debugState, "state: running    child: 1111")

        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 2222, state: .running, updatedAt: "2026-05-09T00:00:02Z"),
            paths: paths)
        for reason in Self.screenContentStateReasons { postStateStreamNotifications(reason: reason, sessionID: sessionID) }

        XCTAssertEqual(controller.debugState, "state: running    child: 1111")

        // The state-shaped reason still refreshes, so the assertion above cannot pass by the
        // notifications simply never being delivered.
        postStateStreamNotifications(reason: TerminalRemoteSessionStateReason.runtimeState.rawValue, sessionID: sessionID)

        XCTAssertEqual(controller.debugState, "state: running    child: 2222")
    }

    /// A pane with no live mirror — an ended session's frozen final render — has no other way to
    /// pick a payload up, so it keeps refreshing on the screen-content reasons.
    @MainActor func testEndedFinalRenderPaneRefreshesOnScreenContentStateReasons() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionID = "session-screen-content-ended"
        let controller = try makeBannerController(sessionID: sessionID, state: .exited, root: root)
        XCTAssertEqual(controller.visibleRenderer, .ghosttyEndedFinalRender)
        XCTAssertTrue(controller.debugState.contains("child: 22"))

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 33, state: .exited, updatedAt: "2026-05-09T00:00:05Z"),
            paths: paths)
        postStateStreamNotifications(reason: TerminalRemoteSessionStateReason.output.rawValue, sessionID: sessionID)

        XCTAssertTrue(controller.debugState.contains("child: 33"))
    }

    /// An interactive session this pane owns resolves to `.ghosttyOwner` immediately, whether or not the
    /// mirror already has a renderable surface (see `resolveVisibleRenderer`'s doc comment) — there is no
    /// separate "preparing" screen for it to sit on first. A first frame arriving later (under a
    /// screen-content reason, e.g. the catch-up `.state` response a live session stamps `state_change`)
    /// must therefore find the terminal surface already showing, not need a renderer transition to
    /// become visible.
    @MainActor func testOwnerPaneShowsMirrorImmediatelyAndKeepsItWhenFirstFrameArrives() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-first-frame-preparing"
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "mirror", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 1111, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)

        let host = FakeGhosttySessionHost()
        host.hasSurface = false
        let controller = makeGhosttyController(sessionID: sessionID, paths: paths, host: host)
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        controller.debugForceRefresh()
        XCTAssertEqual(controller.visibleRenderer, .ghosttyOwner)
        XCTAssertTrue(controller.debugShowsTerminalSurface)

        // The mirror applies the catch-up frame; the renderer was already `.ghosttyOwner`, so nothing
        // about which screen is showing changes.
        host.hasSurface = true
        host.snapshotValue = ghosttySnapshot()
        postStateStreamNotifications(reason: TerminalRemoteSessionStateReason.stateChange.rawValue, sessionID: sessionID)

        XCTAssertEqual(controller.visibleRenderer, .ghosttyOwner)
        XCTAssertTrue(controller.debugShowsTerminalSurface)
    }

    /// A pane that found no render state for an ended session shows "render unavailable" until the
    /// final frame reaches it, which is the same screen-content-reason payload — so it must refresh
    /// on that reason too rather than stay on the unavailable message.
    @MainActor func testUnavailablePanePresentsFinalRenderWhenFrameArrivesUnderStateChange() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-first-frame-unavailable"
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "mirror", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 1111, state: .exited, updatedAt: "2026-05-09T00:00:01Z",
                exitedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let host = FakeGhosttySessionHost()
        host.hasSurface = false
        let controller = makeGhosttyController(sessionID: sessionID, paths: paths, host: host)
        controller.debugForceRefresh()
        XCTAssertEqual(controller.visibleRenderer, .unavailable)
        XCTAssertEqual(controller.debugRenderedOutput, "Terminal render unavailable.")

        // The catch-up payload delivers the session's final render as a host snapshot. The pane
        // holds no renderable surface of its own at this point — it has never mounted the mirror for
        // this ended session — so the snapshot, not surface availability, is what promotes it.
        host.snapshotValue = ghosttySnapshot(text: "final output")
        postStateStreamNotifications(reason: TerminalRemoteSessionStateReason.stateChange.rawValue, sessionID: sessionID)

        XCTAssertEqual(controller.visibleRenderer, .ghosttyEndedFinalRender)
        XCTAssertTrue(controller.debugShowsTerminalSurface)
    }

    /// A viewer pane watching a session another client owns presents no session content: a mostly
    /// blank pane behind a Take Over button. A chatty session's payloads therefore have nothing for
    /// it to re-present, and each refresh they would cost re-resolves attachment and ownership and
    /// re-derives every title in the panel.
    @MainActor func testViewerPaneDoesNotRefreshForScreenContentWhileSurfaceAvailabilityIsUnchanged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-screen-content-viewer"
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "viewer", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)
        let owner = TerminalClient(
            id: "owner-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.upsertClient(owner, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")

        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, preferredAttachmentMode: .viewer, attachClientAction: { _, _ in }, detachClientAction: { _ in })
        XCTAssertEqual(controller.visibleRenderer, .ghosttyTakeoverStatus)

        // Every refresh re-derives the pane's display title, so counting that callback counts
        // refreshes.
        var refreshCount = 0
        controller.onDisplayTitleChanged = { _, _ in refreshCount += 1 }
        for _ in 0..<3 { for reason in Self.screenContentStateReasons { postStateStreamNotifications(reason: reason, sessionID: sessionID) } }

        XCTAssertEqual(refreshCount, 0)

        // The notifications are delivered — a state-shaped reason still refreshes the pane.
        postStateStreamNotifications(reason: TerminalRemoteSessionStateReason.runtimeState.rawValue, sessionID: sessionID)

        XCTAssertEqual(refreshCount, 1)
    }

    /// The one screen-content change an owner pane with no renderable surface yet can present is the
    /// surface becoming renderable, which nothing else about `.ghosttyOwner` changes for. It refreshes
    /// once on that flip and then goes quiet again behind the live-mirror guard, however many payloads
    /// follow.
    @MainActor func testOwnerPaneWithNoSurfaceRefreshesOnceWhenSurfaceBecomesRenderable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-screen-content-flip"
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "mirror", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 1111, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)

        let host = FakeGhosttySessionHost()
        host.hasSurface = false
        let controller = makeGhosttyController(sessionID: sessionID, paths: paths, host: host)
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        controller.debugForceRefresh()
        XCTAssertEqual(controller.visibleRenderer, .ghosttyOwner)

        var refreshCount = 0
        controller.onDisplayTitleChanged = { _, _ in refreshCount += 1 }
        for reason in Self.screenContentStateReasons { postStateStreamNotifications(reason: reason, sessionID: sessionID) }
        XCTAssertEqual(refreshCount, 0)

        host.hasSurface = true
        host.snapshotValue = ghosttySnapshot()
        for reason in Self.screenContentStateReasons { postStateStreamNotifications(reason: reason, sessionID: sessionID) }

        XCTAssertEqual(controller.visibleRenderer, .ghosttyOwner)
        XCTAssertTrue(controller.debugShowsTerminalSurface)
        XCTAssertEqual(refreshCount, 1)
    }

    /// The surface availability a skip is measured against is recorded by every refresh, so it
    /// follows the pane through ownership changes instead of describing a renderer the pane left.
    /// A pane demoted from the live mirror goes quiet on the takeover screen, and when it wins
    /// ownership back it resolves straight to `.ghosttyOwner` again (see `resolveVisibleRenderer`) —
    /// its first frame arriving afterward still triggers exactly one refresh, which it would not if
    /// the availability the skip check compares against were the one recorded while it held the
    /// mirror before demotion.
    @MainActor func testDemotedPaneGoesQuietThenPresentsMirrorAgainWhenOwnershipReturns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "session-screen-content-demotion"
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "mirror", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 1111, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)

        let host = FakeGhosttySessionHost()
        host.snapshotValue = ghosttySnapshot()
        let controller = makeGhosttyController(sessionID: sessionID, paths: paths, host: host)
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        controller.debugForceRefresh()
        XCTAssertEqual(controller.visibleRenderer, .ghosttyOwner)

        // Another client takes the session over. Demotion releases the pane's renderer surface.
        let otherClient = TerminalClient(id: "other-owner", kind: .remote, identity: .init(label: "iPad"), connectedAt: "2026-05-09T00:00:02Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: otherClient, mode: .viewer, paths: paths, attachedAt: "2026-05-09T00:00:02Z")
        try TerminalSessionPersistence.transferOwnership(
            sessionID: sessionID, newOwnerClientID: otherClient.id, paths: paths, transferredAt: "2026-05-09T00:00:03Z")
        host.hasSurface = false
        controller.debugForceRefresh()
        XCTAssertEqual(controller.visibleRenderer, .ghosttyTakeoverStatus)

        var refreshCount = 0
        controller.onDisplayTitleChanged = { _, _ in refreshCount += 1 }
        for reason in Self.screenContentStateReasons { postStateStreamNotifications(reason: reason, sessionID: sessionID) }
        XCTAssertEqual(refreshCount, 0)

        // Ownership comes back; the pane resolves straight to `.ghosttyOwner` even before its first
        // frame repaints (see `resolveVisibleRenderer`).
        try TerminalSessionPersistence.transferOwnership(
            sessionID: sessionID, newOwnerClientID: controller.clientID, paths: paths, transferredAt: "2026-05-09T00:00:04Z")
        controller.debugForceRefresh()
        XCTAssertEqual(controller.visibleRenderer, .ghosttyOwner)

        refreshCount = 0
        host.hasSurface = true
        postStateStreamNotifications(reason: TerminalRemoteSessionStateReason.stateChange.rawValue, sessionID: sessionID)

        XCTAssertEqual(controller.visibleRenderer, .ghosttyOwner)
        XCTAssertEqual(refreshCount, 1)
    }

    @MainActor func testGhosttyViewerTakeoverStatusIgnoresOutputNotificationsWithoutOwnership() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-output-notify", backend: .ghosttyEmbedded, title: "viewer", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "cat", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-output-notify", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:01Z"), paths: paths)
        try "one\n".write(toFile: paths.outputPath, atomically: true, encoding: .utf8)

        let owner = TerminalClient(
            id: "owner-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        let viewer = TerminalClient(
            id: "viewer-client", kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Viewer Mac"),
            connectedAt: "2026-05-09T00:00:01Z")
        try TerminalSessionPersistence.upsertClient(owner, paths: paths)
        try TerminalSessionPersistence.upsertClient(viewer, paths: paths)
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-output-notify", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-output-notify", client: viewer, mode: .viewer, paths: paths, attachedAt: "2026-05-09T00:00:01Z")

        let controller = makeGhosttyController(
            sessionID: "session-output-notify", paths: paths, preferredAttachmentMode: .viewer, attachClientAction: { _, _ in },
            detachClientAction: { _ in })

        controller.debugForceRefresh()
        let initialRenderedOutput = controller.debugRenderedOutput
        XCTAssertEqual(controller.debugRendererSummary, "Renderer: takeover status")
        XCTAssertEqual(controller.debugTakeoverTitle, "Owned by Owner Mac")
        XCTAssertEqual(controller.debugTakeoverMessage, "Take over to view and type here.")

        try "one\ntwo\n".write(toFile: paths.outputPath, atomically: true, encoding: .utf8)
        controller.debugSimulateOutputDidChange()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(controller.debugRenderedOutput, initialRenderedOutput)
    }

    /// Regression coverage for the State-B scrim showing stale body text underneath it. A pane that
    /// requested ownership shows a plain "Waiting for terminal ownership…" line in the body while that
    /// request is outstanding (`isWaitingForRequestedOwnership`, overlay hidden). If the pane stops
    /// waiting without ever becoming owner, `refreshNow`'s `.ghosttyTakeoverStatus` case must clear that
    /// line before showing the overlay, since there is no live content to leave visible underneath (see
    /// `takeoverScrimView`'s doc comment): otherwise the scrim would dim leftover text from a moment
    /// that no longer applies.
    @MainActor func testGhosttyTakeoverStatusClearsStaleWaitingBodyTextOnceNoLongerWaitingForOwnership() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-clears-stale-waiting", backend: .ghosttyEmbedded, title: "owner-seeking", workingDirectory: "/tmp/work",
                shell: "/bin/zsh", command: "cat", createdAt: "2026-05-20T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-clears-stale-waiting", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-20T00:00:01Z"), paths: paths)
        let remoteOwner = TerminalClient(
            id: "remote-owner", kind: .remote, identity: .init(label: "iPad", hostName: "ipad", deviceName: "iPad Pro"),
            connectedAt: "2026-05-20T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-clears-stale-waiting", client: remoteOwner, mode: .owner, paths: paths, attachedAt: "2026-05-20T00:00:00Z")

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.hasSurface = false
        // `attachClientAction` never persists an attachment, so nothing here ever makes this pane the
        // confirmed owner; only its own optimistic attach bookkeeping changes across refreshes.
        let controller = makeGhosttyController(
            sessionID: "session-clears-stale-waiting", paths: paths, host: fakeHost, attachClientAction: { _, _ in }, detachClientAction: { _ in })

        // Construction's own initial refresh (`performInitialRefresh`) is the one refresh where this
        // client has not yet requested any attach: it is mid-request for its own ownership, so the
        // overlay is hidden and the body carries the plain waiting line instead (see
        // `isWaitingForRequestedOwnership`'s doc comment). That same refresh optimistically records a
        // viewer attach for this client (nothing else can attach it as owner while `remoteOwner` holds
        // the session), which is what ends the wait on the very next refresh.
        XCTAssertFalse(controller.debugShowsTakeoverScrim)
        XCTAssertTrue(controller.debugRenderedOutput.contains("Waiting for terminal ownership"))

        // The optimistic viewer attach from the refresh above now reads as "this client was attached",
        // so this refresh gives up seeking ownership (see the `wasObservedAsAttachedOwner` demotion in
        // `refreshNow`) without this pane ever having become owner. The overlay now shows, and the
        // stale waiting line must not still be sitting underneath it.
        controller.debugForceRefresh()

        XCTAssertTrue(controller.debugShowsTakeoverScrim)
        XCTAssertEqual(controller.debugRenderedOutput, "")
    }

    @MainActor func testGhosttyOwnerClearsStaleNotRunningErrorOnceRuntimeRecovers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-runtime-recover", backend: .ghosttyEmbedded, title: "backend", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "uv run api", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-runtime-recover", backend: .ghosttyEmbedded, servicePID: 1, childPID: 1111, state: .exited,
                updatedAt: "2026-05-09T00:00:01Z", exitedAt: "2026-05-09T00:00:01Z"), paths: paths)

        let controller = makeGhosttyController(sessionID: "session-runtime-recover", paths: paths)
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window", hostName: "mac", deviceName: "Owner Mac"),
            connectedAt: "2026-05-09T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: "session-runtime-recover", client: owner, mode: .owner, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
        controller.paste(nil)
        XCTAssertEqual(controller.debugInputStatus, "Session is not running.")

        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-runtime-recover", backend: .ghosttyEmbedded, servicePID: 1, childPID: 2222, state: .running,
                updatedAt: "2026-05-09T00:00:02Z"), paths: paths)

        controller.debugForceRefresh()

        XCTAssertFalse(controller.debugShowsInputStatus)
        XCTAssertEqual(controller.debugInputStatus, "")
    }

    @MainActor func testGhosttyOwnerCloseMarksControllerAndReopenUsesFreshClientAttachment() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: "session-7", backend: .ghosttyEmbedded, title: "backend", workingDirectory: "/tmp/work", shell: "/bin/zsh",
                command: "uv run api", createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-7", backend: .ghosttyEmbedded, servicePID: 1, childPID: 9876, state: .running, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)

        let fakeHost = FakeGhosttySessionHost()
        fakeHost.snapshotValue = ghosttySnapshot(text: "backend")
        fakeHost.effectiveTitle = "backend"
        let firstController = makeGhosttyController(
            sessionID: "session-7", paths: paths, host: fakeHost,
            attachClientAction: { client, mode in
                try TerminalSessionPersistence.attachClient(
                    sessionID: "session-7", client: client, mode: mode, paths: paths, attachedAt: "2026-05-09T00:00:00Z")
            },
            detachClientAction: { clientID in
                try TerminalSessionPersistence.detachClient(id: clientID, paths: paths, detachedAt: "2026-05-09T00:00:01Z")
            })
        firstController.showEmbedded(focus: true)
        let firstClientID = firstController.clientID

        firstController.closeEmbedded()
        await firstController.debugAwaitPendingClientControl()

        XCTAssertTrue(firstController.debugDidCloseWindow)

        let reopenedController = makeGhosttyController(
            sessionID: "session-7", paths: paths, host: fakeHost,
            attachClientAction: { client, mode in
                try TerminalSessionPersistence.attachClient(
                    sessionID: "session-7", client: client, mode: mode, paths: paths, attachedAt: "2026-05-09T00:00:02Z")
            },
            detachClientAction: { clientID in
                try TerminalSessionPersistence.detachClient(id: clientID, paths: paths, detachedAt: "2026-05-09T00:00:03Z")
            })
        reopenedController.showEmbedded(focus: true)
        await reopenedController.debugAwaitPendingClientControl()
        reopenedController.debugForceRefresh()

        let snapshot = try TerminalSessionPersistence.readAttachmentSnapshot(paths: paths)
        let activeOwners = snapshot.attachments.filter { $0.mode == .owner && $0.detachedAt == nil }

        XCTAssertEqual(activeOwners.count, 1)
        XCTAssertEqual(activeOwners.first?.clientID, reopenedController.clientID)
        XCTAssertNotEqual(reopenedController.clientID, firstClientID)
        // The close superseded the first pane's attach before it went out, so that client left no live
        // attachment behind — the stronger form of the guarantee than a row marked detached.
        XCTAssertFalse(snapshot.attachments.contains { $0.clientID == firstClientID && $0.detachedAt == nil })
        XCTAssertEqual(reopenedController.displayTitle, "backend")
        XCTAssertEqual(reopenedController.debugRendererSummary, "Renderer: ghostty-mirror")
    }

    // MARK: - Ended-session banner

    /// Seeds a ghostty-embedded session whose final render is available, in the given runtime state.
    @MainActor private func makeBannerController(
        sessionID: String, state: TerminalSessionState, root: URL,
        connectionStageTracker: TerminalConnectionStageTracker = TerminalConnectionStageTracker(), hasFinalRender: Bool = true,
        holdsFailedState: @escaping @MainActor () -> Bool = { false }
    ) throws -> TerminalSessionPaneViewController {
        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try FileManager.default.createDirectory(atPath: paths.rootDirectory, withIntermediateDirectories: true)
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "banner", workingDirectory: "/tmp/work", shell: "/bin/zsh", command: "cat",
                createdAt: "2026-05-09T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: state, updatedAt: "2026-05-09T00:00:01Z"),
            paths: paths)
        let host = FakeGhosttySessionHost()
        if hasFinalRender { host.snapshotValue = ghosttySnapshot(text: "final output") } else { host.hasSurface = false }
        // Like the app's pane factory: the hold is installed before the first refresh.
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, host: host, performInitialRefresh: false, connectionStageTracker: connectionStageTracker)
        controller.holdsFailedStateForLostShellResume = holdsFailedState
        controller.showEmbedded(focus: true)
        return controller
    }

    /// A failed shell whose replacement is pending keeps what it was showing: no failed banner, and no
    /// "Terminal render unavailable." placeholder in the frame's place. Once the request is refused the
    /// pane presents the failure.
    @MainActor func testFailedSessionWithPendingLostShellResumeShowsNeitherBannerNorPlaceholder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var isPending = true
        let controller = try makeBannerController(
            sessionID: "session-lost-pending", state: .failed, root: root, hasFinalRender: false, holdsFailedState: { isPending })

        XCTAssertFalse(controller.debugBannerVisible)
        XCTAssertNotEqual(controller.debugRenderedOutput, "Terminal render unavailable.")
        // A pane opened straight onto the held failure has no takeover to offer: the session is not running.
        XCTAssertFalse(controller.debugShowsTakeoverButton)
        XCTAssertFalse(controller.debugShowsTakeoverScrim)

        isPending = false
        controller.lostShellResumeHoldDidChange()

        XCTAssertEqual(controller.debugBannerMessage, "Session failed. The process stopped unexpectedly.")
        XCTAssertEqual(controller.debugRenderedOutput, "Terminal render unavailable.")
    }

    /// A failure nothing will replace (a process, an agent, a shell that exited) shows at once.
    @MainActor func testFailedSessionNobodyWillReplaceShowsBannerAndPlaceholderImmediately() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(
            sessionID: "session-lost-not-candidate", state: .failed, root: root, hasFinalRender: false, holdsFailedState: { false })

        XCTAssertEqual(controller.debugBannerMessage, "Session failed. The process stopped unexpectedly.")
        XCTAssertEqual(controller.debugRenderedOutput, "Terminal render unavailable.")
    }

    /// A refusal because the shell's folder is gone ends the hold with its own notice, not the generic one.
    @MainActor func testPendingLostShellResumeRefusedForMissingFolderShowsFolderNotice() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var isPending = true
        let controller = try makeBannerController(
            sessionID: "session-lost-folder", state: .failed, root: root, hasFinalRender: false, holdsFailedState: { isPending })

        isPending = false
        controller.showLostShellFolderMissing()
        controller.lostShellResumeHoldDidChange()

        XCTAssertEqual(controller.debugBannerMessage, "Folder no longer exists")
    }

    /// A pane whose session exited keeps rendering the frozen final Ghostty frame, which is
    /// indistinguishable from a live terminal. The banner is what tells the user it is dead.
    @MainActor func testExitedSessionShowsReadOnlyBanner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-exited", state: .exited, root: root)

        XCTAssertTrue(controller.debugBannerVisible)
        XCTAssertEqual(controller.debugBannerMessage, "Session ended. This pane is read-only.")
    }

    /// A session that died on its own reads as a failure, not as a clean exit the user asked for.
    @MainActor func testFailedSessionShowsFailedBanner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-failed", state: .failed, root: root)

        XCTAssertTrue(controller.debugBannerVisible)
        XCTAssertEqual(controller.debugBannerMessage, "Session failed. The process stopped unexpectedly.")
    }

    @MainActor func testRunningSessionShowsNoBanner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-running", state: .running, root: root)

        XCTAssertFalse(controller.debugBannerVisible)
        XCTAssertFalse(controller.debugBannerHasPersistentNotice)
    }

    /// The case the feature exists for: the user is looking at a live pane when the shell exits
    /// under them. The banner has to appear on that transition, not only on a pane opened afterward.
    @MainActor func testBannerAppearsWhenRunningSessionExitsUnderOpenPane() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-transition", state: .running, root: root)
        XCTAssertFalse(controller.debugBannerVisible)

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-banner-transition", backend: .ghosttyEmbedded, servicePID: 1, childPID: nil, state: .exited,
                updatedAt: "2026-05-09T00:00:02Z"), paths: paths)
        controller.debugSimulateRuntimeStateDidChange()

        XCTAssertTrue(controller.debugBannerVisible)
        XCTAssertEqual(controller.debugBannerMessage, "Session ended. This pane is read-only.")
    }

    /// A restarted session must not keep claiming to be dead.
    @MainActor func testBannerClearsWhenSessionBecomesRunningAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-revive", state: .exited, root: root)
        XCTAssertTrue(controller.debugBannerVisible)

        let paths = TerminalSessionPaths(rootDirectory: root.path)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(
                sessionID: "session-banner-revive", backend: .ghosttyEmbedded, servicePID: 1, childPID: 22, state: .running,
                updatedAt: "2026-05-09T00:00:03Z"), paths: paths)
        controller.debugSimulateRuntimeStateDidChange()

        XCTAssertFalse(controller.debugBannerVisible)
    }

    // MARK: - Disconnected-device banner

    /// The case this exists for: the device hosting a running session goes away. The pane keeps the
    /// device's last frame — pruning is gated on an authoritative overview — so without the notice the
    /// user is looking at a normal-looking terminal that silently does nothing.
    @MainActor func testRunningSessionOnAnUnreachableDeviceShowsTheDisconnectedNotice() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-offline", state: .running, root: root)
        XCTAssertFalse(controller.debugBannerVisible)

        let provider = try XCTUnwrap(controller.stateProvider as? PersistenceBackedTerminalSessionStateProvider)
        provider.connectionStageTracker.streamLost()
        provider.connectionStageTracker.graceElapsed()
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertTrue(controller.debugBannerVisible)
        XCTAssertEqual(controller.debugBannerMessage, TerminalPaneBannerNotice.disconnected.message)
    }

    /// The outage ends and the pane goes back to saying nothing: an outage that self-heals in seconds
    /// must not leave a notice behind claiming otherwise.
    @MainActor func testDisconnectedNoticeClearsWhenTheDeviceComesBack() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-recovered", state: .running, root: root)
        let provider = try XCTUnwrap(controller.stateProvider as? PersistenceBackedTerminalSessionStateProvider)
        provider.connectionStageTracker.streamLost()
        provider.connectionStageTracker.graceElapsed()
        controller.debugSimulateStateStreamConnectionDidChange()
        XCTAssertTrue(controller.debugBannerVisible)

        provider.connectionStageTracker.frameReceived()
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertFalse(controller.debugBannerVisible)
        XCTAssertFalse(controller.debugBannerHasPersistentNotice)
    }

    /// A session that ended keeps saying so even while the link to its device is down: the process is
    /// gone whatever the connection does, and the drop is the daemon's expected refusal to stream an
    /// ended session rather than an outage worth reporting.
    @MainActor func testEndedSessionKeepsItsNoticeWhileTheDeviceIsUnreachable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-ended-offline", state: .exited, root: root)

        let provider = try XCTUnwrap(controller.stateProvider as? PersistenceBackedTerminalSessionStateProvider)
        provider.connectionStageTracker.streamLost()
        provider.connectionStageTracker.graceElapsed()
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertEqual(controller.debugBannerMessage, TerminalPaneBannerNotice.sessionEnded.message)
    }

    /// Typing into a pane whose device is unreachable reports the reason instead of the keystrokes
    /// vanishing without a word.
    @MainActor func testTypingIntoADisconnectedSessionReportsTheDroppedConnection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-typing-offline", state: .running, root: root)
        let provider = try XCTUnwrap(controller.stateProvider as? PersistenceBackedTerminalSessionStateProvider)
        provider.connectionStageTracker.streamLost()
        provider.connectionStageTracker.graceElapsed()
        controller.debugSimulateStateStreamConnectionDidChange()

        _ = controller.handleKeyEvent(try keyEvent(keyCode: kVK_ANSI_A, characters: "a", modifiers: []))

        XCTAssertEqual(controller.debugInputStatus, TerminalPaneBannerNotice.disconnected.message)
    }

    /// The 1s stage 1 grace (`TerminalConnectionNotice.bannerGraceSeconds`) exists to keep an ordinary
    /// blip quiet: `isStateStreamDisconnected` goes true the instant the stream is lost, but the banner
    /// stays hidden until `graceElapsed()` fires (or the device turns out to be unreachable). A keystroke
    /// typed inside that window must take the same path as one typed on a fully connected pane -- no red
    /// status row, no banner flash -- since the banner is showing nothing for the row to agree with.
    /// Regression test: before gating `reportDisconnectedInputAttempt` on `isStateStreamBannerVisible`,
    /// this wrote the "Reconnecting…" status row (and called `banner.flash()`) the moment the stream was
    /// lost, well before the banner itself ever appeared.
    @MainActor func testTypingDuringTheStage1GraceRaisesNoDisconnectedNotice() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-typing-grace", state: .running, root: root)
        let provider = try XCTUnwrap(controller.stateProvider as? PersistenceBackedTerminalSessionStateProvider)

        // The stream is lost, but the grace has not elapsed: the banner stays hidden.
        provider.connectionStageTracker.streamLost()
        controller.debugSimulateStateStreamConnectionDidChange()
        XCTAssertFalse(controller.debugBannerVisible, "sanity: still inside the grace, banner hidden")

        _ = controller.handleKeyEvent(try keyEvent(keyCode: kVK_ANSI_A, characters: "a", modifiers: []))

        XCTAssertEqual(
            controller.debugInputStatus, "", "a keystroke during the grace must not raise the disconnected notice on a banner the user cannot see")
        XCTAssertFalse(controller.debugShowsInputStatus)
    }

    /// Stage 1 (grace elapsed, still reconnecting) carries no recovery action: an ordinary blip is not
    /// evidence the device is actually unreachable, so the banner has nothing for Retry to redial past.
    @MainActor func testReconnectingBannerCarriesNoRetryAction() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var tracker = TerminalConnectionStageTracker()
        tracker.streamLost()
        tracker.graceElapsed()
        let controller = try makeBannerController(
            sessionID: "session-banner-reconnecting", state: .running, root: root, connectionStageTracker: tracker)
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertTrue(controller.debugBannerVisible)
        XCTAssertEqual(controller.debugBannerMessage, TerminalConnectionNotice.reconnectingText)
        XCTAssertNil(controller.banner.debugActionTitle)
    }

    /// The stage 1 banner is informational chrome drawn over a terminal that is still the user's to
    /// click into: a click that lands in its footprint must reach the pane (focus, selection) rather
    /// than die on the HUD. Asked of the real AppKit `hitTest` on a laid-out view, not a flag.
    @MainActor func testReconnectingBannerPassesClicksThroughToTheTerminal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var tracker = TerminalConnectionStageTracker()
        tracker.streamLost()
        tracker.graceElapsed()
        let controller = try makeBannerController(
            sessionID: "session-banner-reconnecting-clicks", state: .running, root: root, connectionStageTracker: tracker)
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertTrue(controller.debugBannerVisible)
        XCTAssertTrue(
            controller.banner.debugClickOnLabelPassesThrough, "a banner with nothing to click must not swallow clicks meant for the terminal")
    }

    /// Stage 2 is the one connection banner with a control (Retry), and even then only the button
    /// itself takes the click: the label beside it stays transparent so a click there still reaches
    /// the terminal. The laid-out frame check inside the debug seams guards against a zero-sized
    /// banner making the pass-through assertion vacuous.
    @MainActor func testUnreachableBannerTakesClicksOnlyOnItsRetryButton() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var tracker = TerminalConnectionStageTracker()
        tracker.enterUnreachable()
        let controller = try makeBannerController(
            sessionID: "session-banner-unreachable-clicks", state: .running, root: root, connectionStageTracker: tracker)
        controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertTrue(controller.debugBannerVisible)
        XCTAssertTrue(controller.banner.debugClickOnActionReachesButton, "the Retry button needs to take its own click")
        XCTAssertTrue(controller.banner.debugClickOnLabelPassesThrough, "the label beside Retry must not swallow clicks meant for the terminal")
    }

    /// Stage 2 (every candidate address failed to dial) is the one case with something for the user to
    /// do about it: the banner carries a Retry action, and tapping it must reach the provider's
    /// `retryStateStreamConnection()`, exactly as `DeviceTerminalSessionStateModel` wires it in
    /// production, rather than any built-in banner behavior.
    @MainActor func testUnreachableBannerShowsRetryActionThatCallsThrough() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var tracker = TerminalConnectionStageTracker()
        tracker.enterUnreachable()
        let controller = try makeBannerController(
            sessionID: "session-banner-unreachable", state: .running, root: root, connectionStageTracker: tracker)
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertTrue(controller.debugBannerVisible)
        XCTAssertEqual(controller.debugBannerMessage, TerminalConnectionNotice.unreachableText)
        XCTAssertEqual(controller.banner.debugActionTitle, TerminalConnectionNotice.retryActionTitle)

        let provider = try XCTUnwrap(controller.stateProvider as? PersistenceBackedTerminalSessionStateProvider)
        controller.banner.debugTapAction()

        XCTAssertEqual(provider.retryRequestCount, 1)
    }

    /// Typing into a pane whose device is unreachable pulses the banner and reports the stage-2 wording,
    /// same as the ordinary stage-1 disconnected case, and stays unconsumed: the keystroke still falls
    /// through rather than being swallowed by the notice.
    @MainActor func testTypingWhileUnreachablePulsesAndIsNotConsumed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var tracker = TerminalConnectionStageTracker()
        tracker.enterUnreachable()
        let controller = try makeBannerController(
            sessionID: "session-banner-typing-unreachable", state: .running, root: root, connectionStageTracker: tracker)
        controller.debugSimulateStateStreamConnectionDidChange()

        let consumed = controller.handleKeyEvent(try keyEvent(keyCode: kVK_ANSI_A, characters: "a", modifiers: []))

        XCTAssertFalse(consumed, "the keystroke must still fall through, not be swallowed by the notice")
        XCTAssertEqual(controller.debugInputStatus, TerminalConnectionNotice.unreachableText)
    }

    /// The reason left on the input status row is retired when the link returns. The row is what the
    /// debug dump reports the pane's input state from, so a stale "connection lost" there describes a
    /// pane that is working again.
    @MainActor func testDisconnectedInputStatusIsRetiredWhenTheLinkReturns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-input-status-recovered", state: .running, root: root)
        let provider = try XCTUnwrap(controller.stateProvider as? PersistenceBackedTerminalSessionStateProvider)
        provider.connectionStageTracker.streamLost()
        provider.connectionStageTracker.graceElapsed()
        controller.debugSimulateStateStreamConnectionDidChange()
        _ = controller.handleKeyEvent(try keyEvent(keyCode: kVK_ANSI_A, characters: "a", modifiers: []))
        XCTAssertEqual(controller.debugInputStatus, TerminalPaneBannerNotice.disconnected.message)

        provider.connectionStageTracker.frameReceived()
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertEqual(controller.debugInputStatus, "")
        XCTAssertFalse(controller.debugShowsInputStatus)
    }

    /// Typing during stage 1 leaves "Reconnecting…" on the row. If the stream then escalates straight to
    /// stage 2 without another keystroke to refresh it, the row must follow: nothing else revisits a
    /// message a keystroke wrote, so only the stage-change sync keeps it from reading "Reconnecting…"
    /// forever on a device that has since gone fully unreachable.
    @MainActor func testInputStatusFollowsEscalationFromReconnectingToUnreachable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-input-status-escalates", state: .running, root: root)
        let provider = try XCTUnwrap(controller.stateProvider as? PersistenceBackedTerminalSessionStateProvider)

        provider.connectionStageTracker.streamLost()
        provider.connectionStageTracker.graceElapsed()
        controller.debugSimulateStateStreamConnectionDidChange()
        _ = controller.handleKeyEvent(try keyEvent(keyCode: kVK_ANSI_A, characters: "a", modifiers: []))
        XCTAssertEqual(controller.debugInputStatus, TerminalPaneBannerNotice.disconnected.message)

        provider.connectionStageTracker.enterUnreachable()
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertEqual(controller.debugInputStatus, TerminalPaneBannerNotice.unreachable.message)

        provider.connectionStageTracker.frameReceived()
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertEqual(controller.debugInputStatus, "")
    }

    /// The row holds one message at a time, so the reconnect clears only its own: a status the user is
    /// looking at for an unrelated reason says nothing about the connection and must survive.
    @MainActor func testReconnectingLeavesAnUnrelatedInputStatusAlone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-input-status-unrelated", state: .running, root: root)
        let provider = try XCTUnwrap(controller.stateProvider as? PersistenceBackedTerminalSessionStateProvider)
        provider.connectionStageTracker.streamLost()
        provider.connectionStageTracker.graceElapsed()
        controller.debugSimulateStateStreamConnectionDidChange()
        controller.updateInputStatus(message: "Take over ownership before sending terminal input.", isError: true)

        provider.connectionStageTracker.frameReceived()
        controller.debugSimulateStateStreamConnectionDidChange()

        XCTAssertEqual(controller.debugInputStatus, "Take over ownership before sending terminal input.")
    }

    /// Precedence between the two facts a pane's persistent notice reports, as a pure rule.
    @MainActor func testPersistentNoticeSelection() {
        func resolve(_ state: TerminalSessionState?, _ stage: TerminalConnectionStage, visible: Bool, folderMissing: Bool = false)
            -> TerminalPaneBannerNotice?
        {
            TerminalPaneBannerNotice.resolve(
                runtimeState: state, connectionStage: stage, isBannerVisible: visible, lostShellFolderIsMissing: folderMissing)
        }
        XCTAssertNil(resolve(.running, .connected, visible: true))
        XCTAssertNil(resolve(.starting, .connected, visible: true))
        XCTAssertNil(resolve(nil, .connected, visible: true))
        // The banner stays down until the tracker says to show it, even mid-outage (the grace window).
        XCTAssertNil(resolve(.running, .reconnecting, visible: false))
        XCTAssertEqual(resolve(.running, .reconnecting, visible: true), .disconnected)
        // An unreachable device is exactly the case where the session's state is unknown.
        XCTAssertEqual(resolve(nil, .reconnecting, visible: true), .disconnected)
        XCTAssertEqual(resolve(.running, .unreachable, visible: true), .unreachable)
        // A stopped session wins: the process is gone whatever the link is doing.
        XCTAssertEqual(resolve(.exited, .unreachable, visible: true), .sessionEnded)
        XCTAssertEqual(resolve(.failed, .unreachable, visible: true), .sessionFailed)
        // A lost shell whose folder is gone says so in place of the generic failure, and only for a failed session.
        XCTAssertEqual(resolve(.failed, .connected, visible: false, folderMissing: true)?.message, "Folder no longer exists")
        XCTAssertEqual(resolve(.exited, .connected, visible: false, folderMissing: true), .sessionEnded)
    }

    /// Typing into a dead pane stays unconsumed — the pulse is emphasis only and must not start
    /// swallowing keys that would otherwise fall through.
    @MainActor func testTypingIntoEndedSessionIsNotConsumed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = try makeBannerController(sessionID: "session-banner-typing", state: .exited, root: root)

        XCTAssertFalse(controller.handleKeyEvent(try keyEvent(keyCode: kVK_ANSI_A, characters: "a", modifiers: [])))
        XCTAssertTrue(controller.debugBannerVisible)
    }

    /// The pane's last reference can be dropped by a background task (e.g. a finished detached
    /// takeover task holding the final reference), so its deinit must not deallocate its AppKit
    /// members off the main thread. The box makes the off-main last release deterministic; draining
    /// the main queue afterward proves the shipped `mainThreadReleaseBag` release actually runs.
    @MainActor func testControllerLastReleaseOffMainDoesNotTrap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        final class Box: @unchecked Sendable { var controller: TerminalSessionPaneViewController? }
        let box = Box()
        box.controller = TerminalSessionPaneViewController(
            sessionID: "session-1", paths: .init(rootDirectory: root.path),
            stateProvider: PersistenceBackedTerminalSessionStateProvider(paths: .init(rootDirectory: root.path)),
            attachClientAction: persistenceBackedAttachAction(.init(rootDirectory: root.path)),
            detachClientAction: persistenceBackedDetachAction(.init(rootDirectory: root.path)))

        await Task.detached { box.controller = nil }.value
        await Task { @MainActor in }.value
    }

    /// Thread-safe box `DeinitTrackingGhosttySessionHost.deinit` reports into, since deinit for a
    /// `@MainActor` protocol conformer still runs on whatever thread drops the object's last reference.
    private final class HostDeinitThreadRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _wasMainThread: Bool?
        var wasMainThread: Bool? {
            lock.lock()
            defer { lock.unlock() }
            return _wasMainThread
        }
        func record(_ value: Bool) {
            lock.lock()
            defer { lock.unlock() }
            _wasMainThread = value
        }
    }

    /// Minimal `TerminalGhosttySessionHosting` fake whose only job is to report which thread tore it
    /// down. Its `attach` is a no-op — unlike `FakeGhosttySessionHost` it never adds anything to
    /// `terminalContainer` — so this test proves the controller's *stored reference* to the host
    /// (`activeGhosttySessionHost`/`clientGhosttySessionHost`) is released on the main thread on its
    /// own merit, independent of whatever the view hierarchy happens to retain.
    @MainActor private final class DeinitTrackingGhosttySessionHost: TerminalGhosttySessionHosting {
        var connectionStageTracker = TerminalConnectionStageTracker()
        var activeOwnerClientIDValue: String?
        private let recorder: HostDeinitThreadRecorder
        init(recorder: HostDeinitThreadRecorder) { self.recorder = recorder }
        deinit { recorder.record(Thread.isMainThread) }
        func attach(client: TerminalClient, mode: TerminalAttachmentMode, into container: NSView?) throws {
            if mode == .owner { activeOwnerClientIDValue = client.id }
        }
        func releaseRendererSurface() {}
        func setFocused(_ focused: Bool, for clientID: String) {}
        func focusWindow(_ window: NSWindow?) {}
        @discardableResult func handleKeyEvent(_ event: NSEvent, for clientID: String) -> Bool { false }
        @discardableResult func synchronizeSurfaceGeometry() -> Bool { true }
        func activeOwnerClientID() -> String? { activeOwnerClientIDValue }
        var effectiveTitle: String { "ghostty" }
        var effectiveWorkingDirectory: String { "/tmp/work" }
        func hasRenderableSurface() -> Bool { true }
        func requestSurfaceRefresh() {}
        func prepareRenderStateExport() {}
        func snapshot() -> GhosttyTerminalSnapshot? { nil }
        func snapshotText() -> String? { nil }
        func sessionSnapshot() -> GhosttyTerminalSnapshot? { nil }
        func sessionSnapshotText() -> String? { nil }
        func applyTerminalTextSize(_ size: TerminalTextSize) {}
        func copySelectionToPasteboard() {}
        func selectAll() {}
        func pasteClipboardContents() -> Bool { false }
        @discardableResult func sendTextAsPaste(_ text: String) -> Bool { false }
        @discardableResult func performBindingAction(_ action: String) -> Bool { false }
        @discardableResult func sendScroll(horizontal: CGFloat, vertical: CGFloat, scrollMods: Int32, pointerPosition: TerminalScrollPointerPosition?)
            -> Bool
        { false }
        @discardableResult func clearScreenAndScrollback() -> Bool { false }
        var debugSearchState: GhosttyTerminalSearchDebugState {
            GhosttyTerminalSearchDebugState(isVisible: false, query: "", total: nil, selected: nil)
        }
        var debugSurfaceRefreshRequestCount: Int { 0 }
        func debugVisibleSurfaceText() -> String? { nil }
        func debugSurfaceSelectionText() -> String? { nil }
    }

    /// Builds an owner-mode pane whose Ghostty host resolution actually runs — mirroring
    /// `testRuntimeNotificationDuringOwnerHostCreationDoesNotReenterAttachResolution`'s persisted
    /// launch/runtime state plus an owner attachment record, then `debugForceRefresh()` to drive
    /// `ensureGhosttyHostAttached` → `switchGhosttySessionHostIfNeeded`, the only place that stores the
    /// host. `host` is local to this helper so the sole surviving strong references once it returns are
    /// the controller's own (`activeGhosttySessionHost`, `clientGhosttySessionHost`, and the new
    /// `activeGhosttySessionHostForMainThreadRelease` release-bag entry) — nothing in the test body
    /// itself keeps the host alive.
    @MainActor private func makeOwnerControllerWithAttachedTrackedHost(
        sessionID: String, paths: TerminalSessionPaths, recorder: HostDeinitThreadRecorder
    ) throws -> TerminalSessionPaneViewController {
        try TerminalSessionPersistence.writeLaunchConfiguration(
            .init(
                sessionID: sessionID, backend: .ghosttyEmbedded, title: "host-release", workingDirectory: "/tmp/host-release", shell: "/bin/zsh",
                command: nil, createdAt: "2026-07-23T00:00:00Z", workspaceID: "workspace-1", kind: .shell), paths: paths)
        try TerminalSessionPersistence.writeRuntimeState(
            .init(sessionID: sessionID, backend: .ghosttyEmbedded, servicePID: 1, childPID: 2, state: .running, updatedAt: "2026-07-23T00:00:01Z"),
            paths: paths)
        let host = DeinitTrackingGhosttySessionHost(recorder: recorder)
        let controller = makeGhosttyController(
            sessionID: sessionID, paths: paths, preferredAttachmentMode: .owner, performInitialRefresh: false, sessionHostProvider: { _, _ in host })
        let owner = TerminalClient(
            id: controller.clientID, kind: .local, identity: .init(label: "Spaces window"), connectedAt: "2026-07-23T00:00:00Z")
        try TerminalSessionPersistence.attachClient(
            sessionID: sessionID, client: owner, mode: .owner, paths: paths, attachedAt: "2026-07-23T00:00:00Z")
        controller.debugForceRefresh()
        return controller
    }

    /// `switchGhosttySessionHostIfNeeded` resolves a renderer host whose `GhosttyMirrorTerminalView`
    /// is not always inside `view`'s hierarchy (a viewer pane never attaches it, and
    /// `releaseGhosttySurfaceIfNeeded`/this same switch strip `terminalContainer`'s subviews). So the
    /// view-root retain `mainThreadReleaseBag` alone cannot guarantee the host tears down on the main
    /// thread — this proves the controller's dedicated host retain covers it: dropping the controller's
    /// last reference from a detached task must still deallocate the tracked host on the main thread.
    @MainActor func testControllerLastReleaseOffMainReleasesActiveSessionHostOnMainThread() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = TerminalSessionPaths(rootDirectory: root.path)

        let recorder = HostDeinitThreadRecorder()
        final class Box: @unchecked Sendable { var controller: TerminalSessionPaneViewController? }
        let box = Box()
        box.controller = try makeOwnerControllerWithAttachedTrackedHost(sessionID: "session-host-release", paths: paths, recorder: recorder)

        await Task.detached { box.controller = nil }.value
        await Task { @MainActor in }.value

        XCTAssertEqual(recorder.wasMainThread, true)
    }
}

/// Exercises `TerminalPaneBanner`'s two state layers. The pane's persistent notice and the link
/// coordinator's transient banners share one instance, so precedence between them is a contract
/// worth pinning: a transient banner wins while it is up, and dismissing it restores the persistent
/// notice instead of leaving the pane looking interactive again.
final class TerminalPaneBannerTests: XCTestCase {
    @MainActor private func makeBanner() -> (TerminalPaneBanner, NSView) {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        return (TerminalPaneBanner(hostView: host), host)
    }

    /// A banner's last reference can be dropped by a background task (any async caller that
    /// captured its owning pane controller), so deinit must not assert main-actor isolation.
    /// `MainActor.assumeIsolated` in deinit trapped exactly here — a CI-only SIGTRAP, because the
    /// off-main last release needs a slow-scheduled background holder to lose the race. The box
    /// makes that ordering deterministic: the detached task provably performs the final release.
    @MainActor func testLastReleaseOffMainDoesNotTrap() async {
        final class Box: @unchecked Sendable { var banner: TerminalPaneBanner? }
        let box = Box()
        box.banner = TerminalPaneBanner(hostView: NSView())
        await Task.detached { box.banner = nil }.value
    }

    @MainActor func testPersistentNoticeShowsUntilCleared() {
        let (banner, _) = makeBanner()
        XCTAssertFalse(banner.debugIsVisible)

        banner.showPersistent(.sessionEnded, action: nil)
        XCTAssertTrue(banner.debugIsVisible)
        XCTAssertEqual(banner.debugMessage, TerminalPaneBannerNotice.sessionEnded.message)

        banner.clearPersistent()
        XCTAssertFalse(banner.debugIsVisible)
    }

    @MainActor func testTransientBannerOverridesPersistentNoticeAndRestoresItOnDismiss() {
        let (banner, _) = makeBanner()
        banner.showPersistent(.sessionEnded, action: nil)

        banner.showProgress(message: "Fetching link…") {}
        XCTAssertEqual(banner.debugMessage, "Fetching link…")

        banner.dismiss()
        XCTAssertTrue(banner.debugIsVisible)
        XCTAssertEqual(banner.debugMessage, TerminalPaneBannerNotice.sessionEnded.message)
    }

    /// The trailing action slot is visible exactly when the caller supplies one, sharing the same slot
    /// the transient Cancel button uses. `.unreachable` is the only kind the pane ever pairs with an
    /// action (a Retry the user can act on); `.disconnected`'s "Reconnecting…" and every other kind have
    /// no recovery action to offer and must leave the slot empty.
    @MainActor func testPersistentActionShowsOnlyWhenTheNoticeCarriesOne() {
        let (banner, _) = makeBanner()

        banner.showPersistent(.disconnected, action: nil)
        XCTAssertNil(banner.debugActionTitle)

        var tapped = false
        banner.showPersistent(.unreachable, action: TerminalPaneBannerAction(title: TerminalConnectionNotice.retryActionTitle) { tapped = true })
        XCTAssertEqual(banner.debugActionTitle, TerminalConnectionNotice.retryActionTitle)

        banner.debugTapAction()
        XCTAssertTrue(tapped, "tapping the action button must invoke the handler the caller supplied")

        banner.showPersistent(.sessionEnded, action: nil)
        XCTAssertNil(banner.debugActionTitle, "a kind with no action must clear whatever action the previous notice showed")
    }

    /// An action notice shows its actions beside the message; picking one dismisses the banner first so an
    /// action that presents a banner of its own (a retry's progress) is not wiped by the dismissal.
    @MainActor func testActionNoticeShowsItsActionsAndDismissesBeforeRunningOne() {
        let (banner, _) = makeBanner()
        var picked: [String] = []
        var visibleWhenRun: [Bool] = []
        banner.showNotice(
            "Port 4321 is in use.",
            actions: [
                TerminalPaneBannerAction(title: "Use 4322 instead") {
                    picked.append("use")
                    visibleWhenRun.append(banner.debugIsVisible)
                }, TerminalPaneBannerAction(title: "Show ports") { picked.append("show") },
            ])
        XCTAssertEqual(banner.debugMessage, "Port 4321 is in use.")
        XCTAssertEqual(banner.debugActionTitle, "Use 4322 instead")
        XCTAssertEqual(banner.debugSecondaryActionTitle, "Show ports")

        banner.debugTapAction()
        XCTAssertEqual(picked, ["use"])
        XCTAssertEqual(visibleWhenRun, [false], "the banner is dismissed before the action runs")

        banner.showNotice("Again.", actions: [TerminalPaneBannerAction(title: "Only") {}])
        XCTAssertNil(banner.debugSecondaryActionTitle)
        banner.showNotice("Plain notice.")
        XCTAssertNil(banner.debugActionTitle, "a plain notice carries no actions")
    }

    @MainActor func testDismissHidesBannerWhenNoPersistentNoticeIsSet() {
        let (banner, _) = makeBanner()
        banner.showNotice("Heads up.")
        XCTAssertTrue(banner.debugIsVisible)

        banner.dismiss()
        XCTAssertFalse(banner.debugIsVisible)
    }

    /// Clearing the pane's notice while a link fetch is on screen must not yank the transient
    /// banner out from under it.
    @MainActor func testClearingPersistentNoticeLeavesActiveTransientBannerUp() {
        let (banner, _) = makeBanner()
        banner.showPersistent(.sessionEnded, action: nil)
        banner.showProgress(message: "Fetching link…") {}

        banner.clearPersistent()
        XCTAssertTrue(banner.debugIsVisible)
        XCTAssertEqual(banner.debugMessage, "Fetching link…")

        banner.dismiss()
        XCTAssertFalse(banner.debugIsVisible)
    }
}
