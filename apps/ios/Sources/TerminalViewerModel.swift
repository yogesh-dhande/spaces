import CryptoKit
import Darwin
import Foundation
import Network
import Observation
import UIKit
import spacesdevicecore
import spacesterminalcore
import spacesterminalmobileghostty

private let terminalViewerTraceEnabled = ProcessInfo.processInfo.environment["SPACES_MOBILE_TERMINAL_TRACE"] == "1"

private func terminalViewerTrace(_ sessionID: String, _ message: @autoclosure () -> String) {
    guard terminalViewerTraceEnabled else { return }
    fputs("spaces-mobile-terminal-trace t=\(terminalViewerTraceSeconds()) ios-viewer session=\(sessionID) \(message())\n", stderr)
    fflush(stderr)
}

private func terminalViewerTraceSeconds() -> String { String(format: "%.3f", Date().timeIntervalSince1970) }

private enum TerminalViewerRenderMode: String {
    case status
    case ownerBootstrapping
    case ownerLive = "ghostty-mirror"
    case ended
}

enum TerminalViewerPhase: Equatable {
    case unavailable
    case ended
    case starting
    case connecting(owner: Bool)
    case ownerBusy
    case ownerSynchronizing
    case ownerInteractive
    case takingOver
    case viewingOtherOwner
}

private enum TerminalLinkPreviewRequestError: Error { case stale }

/// What a resolved terminal link previews as. Every case carries the on-device local cache file the
/// sheet renders. A plain web page has no device-previewable artifact kind and is not represented
/// here; it opens through `TerminalSafariLink` instead (see `TerminalViewerModel.safariLink`).
enum TerminalLinkPreviewContent: Equatable {
    case quickLook(URL)
    case text(URL)
    case markdown(URL)
    case htmlFile(URL)

    var url: URL {
        switch self {
        case .quickLook(let url), .text(let url), .markdown(let url), .htmlFile(let url): return url
        }
    }

    /// Stable case name for the e2e render dump; not user-facing.
    var caseName: String {
        switch self {
        case .quickLook: return "quickLook"
        case .text: return "text"
        case .markdown: return "markdown"
        case .htmlFile: return "htmlFile"
        }
    }
}

struct TerminalLinkPreview: Identifiable, Equatable {
    let id: String
    let title: String
    let kind: SpacesDeviceTerminalLinkArtifactKind?
    let content: TerminalLinkPreviewContent
}

/// A resolved plain web page link, presented in an in-app Safari sheet (`SFSafariViewController`)
/// rather than the isolated preview viewer: Safari's per-app persistent website data gives
/// authenticated links (e.g. claude.ai artifacts) working cookies and autofill, which the isolated
/// web view cannot offer.
struct TerminalSafariLink: Identifiable, Equatable {
    let id: String
    let url: URL
}

extension SpacesDeviceTerminalLinkArtifactKind {
    /// User-facing noun for error copy, e.g. "The media link did not return \(previewNoun) content."
    fileprivate var previewNoun: String {
        switch self {
        case .image: return "image"
        case .video: return "video"
        case .pdf: return "PDF"
        case .markdown: return "Markdown"
        case .text: return "text"
        case .html: return "HTML"
        }
    }
}

@MainActor @Observable final class TerminalViewerModel {
    /// The one viewer-attach operation allowed for one model lifecycle. Both reconnect and foreground
    /// resume await this operation, so a late reconnect cannot reattach over a completed takeover.
    private struct ViewerAttachmentOperation {
        let lifecycle: UInt64
        let clientID: String
        let commandChannel: SpacesDeviceAPICommandChannel
        let appearance: ThemeAppearance
        let task: Task<GhosttyRemoteSessionStatePayload?, Error>
    }

    private struct AutomaticTakeoverContext {
        let generation: UInt64
        let lifecycle: UInt64
        let clientID: String
    }

    /// A direct state read either admits its own payload, is overtaken by an accepted stream payload
    /// after the read began, or cannot supply a usable state at all. Only foreground ownership needs to
    /// distinguish the first two; other callers retain their existing optional-result contract.
    private enum StateRefreshOutcome {
        case accepted(GhosttyRemoteSessionStatePayload)
        case superseded(GhosttyRemoteSessionStatePayload)
        case unavailable
    }

    let session: SpacesDeviceTerminalSessionSummary
    let settings: SpacesMobileConnectionSettings
    /// Demo Mode is view-only: the backend serves a recorded transcript and rejects every write. The
    /// viewer honors that by rendering the recorded frame through the read-only ended-surface path,
    /// never attempting ownership takeover, and never offering an input affordance — so the recorded
    /// transcript stays visible and scrollable while typing, take-over, and the composer are absent.
    let isDemoMode: Bool
    /// `"list"` or `"deep_link"`, for `terminal_open_begin`'s `source` attribute: where this open was
    /// reached from. Carried on the model (rather than read at the emit site) because the route that
    /// decided it (`SelectedTerminalSessionRoute.openSource`) has already been consumed by the time
    /// `start()` runs.
    private let openSource: String
    private let onAuthenticationRequired: @MainActor @Sendable (String) -> Void
    private let onOpenTerminalDeepLink: @MainActor @Sendable (SpacesTerminalDeepLink) -> Void
    private let loopbackForwarding: TerminalLoopbackForwarding
    /// Suspends until the app shell's own foreground work has re-raced this device's endpoint candidates
    /// and cached the winner, and returns at once when the shell owes no such refresh. The foreground
    /// redial waits behind it: a stream dials one candidate per attempt, so redialing before the refresh
    /// lands would pick whichever address the reset is about to forget rather than the one that just
    /// answered. See `SpacesMobileAppModel.waitForForegroundEndpointRefresh()`.
    private let awaitForegroundEndpointRefresh: @MainActor @Sendable () async -> Void

    var latestState: GhosttyRemoteSessionStatePayload?
    /// Unit tests inject a uniquely-named pasteboard here so an owner-targeted OSC 52 write never
    /// touches the device's real clipboard. Nil in the app, where the write goes to
    /// `UIPasteboard.general`.
    var pasteboardOverrideForTesting: UIPasteboard?
    var isConnecting: Bool { connectionState == .connecting }
    private var connectionState = TerminalViewerConnectionState.idle
    /// True while a takeover attempt is outstanding and still sending — either the normal in-flight
    /// case or the window where a fresh attempt began sending during a recovery handler's own await.
    var isBusy: Bool {
        switch takeoverAttemptState {
        case .awaitingConfirmation, .sendingAfterRecoveryClearedConfirmation: true
        case .none, .confirmationPendingAfterRecoveryClearedBusy: false
        }
    }
    private var takeoverAttemptState = TerminalViewerTakeoverAttemptState.none {
        didSet {
            let wasAwaiting = oldValue == .awaitingConfirmation || oldValue == .confirmationPendingAfterRecoveryClearedBusy
            guard isAwaitingTakeoverConfirmation != wasAwaiting else { return }
            trace("awaiting_takeover_confirmation value=\(isAwaitingTakeoverConfirmation ? 1 : 0)")
        }
    }
    var isSessionUnavailable = false
    var isSynchronizingOwnership: Bool { ownershipSyncState == .running }
    /// True for the debounce window before a pass starts through its run.
    var isOwnershipSynchronizationScheduled: Bool {
        switch ownershipSyncState {
        case .scheduled, .running: true
        case .idle: false
        }
    }
    private var ownershipSyncState = TerminalViewerOwnershipSyncState.idle {
        didSet {
            if isSynchronizingOwnership != (oldValue == .running) { trace("ownership_sync active=\(isSynchronizingOwnership ? 1 : 0)") }
            let wasScheduled = oldValue == .scheduled || oldValue == .running
            if isOwnershipSynchronizationScheduled != wasScheduled {
                trace("ownership_sync scheduled=\(isOwnershipSynchronizationScheduled ? 1 : 0)")
            }
        }
    }
    var isInputSurfaceReady = false {
        didSet {
            guard isInputSurfaceReady != oldValue else { return }
            trace("input_surface_ready value=\(isInputSurfaceReady ? 1 : 0) accepts_input=\(acceptsInput ? 1 : 0) owner=\(isOwner ? 1 : 0)")
        }
    }
    var errorMessage: String? {
        didSet {
            guard errorMessage != oldValue else { return }
            trace("error_message value=\(sanitizedTraceDetail(errorMessage ?? "nil"))")
        }
    }
    var isPreparingLinkPreview = false
    var linkPreviewErrorMessage: String?
    var linkPreview: TerminalLinkPreview?
    var safariLink: TerminalSafariLink?
    /// Set when a tapped link cannot be opened for a reason the user should read but not act on, e.g. a
    /// loopback link whose port nothing listens on. Cleared at the start of the next link open attempt and
    /// on stop/auth-failure resets, alongside `linkPreviewErrorMessage`.
    var linkNotice: String?
    /// Set when a tapped loopback link's port is already taken on this iPhone; the terminal view asks
    /// whether to open it at another port.
    var portForwardClash: PortForwardClashPrompt?
    /// A tapped link the user has not yet said to open; the terminal view asks in an action sheet.
    var pendingLinkConfirmation: TerminalLinkConfirmation?
    /// A program-supplied link the untrusted-link policy refused; the terminal view says so in an alert.
    var blockedLink: TerminalBlockedLink?
    /// Hands a URL to the system's handler for its scheme. Injected so tests can observe the hand-off
    /// instead of leaving the app.
    @ObservationIgnored private let openSystemURL: @MainActor (URL) -> Void

    /// Rich-composer draft. The draft text is a two-way binding for the composer's text field; the
    /// attachments and sending/error flags are mutated only through the composer API below. The draft
    /// survives the composer sheet being dismissed and reopened because the model outlives the sheet
    /// (it is `@State` on the detail view), so a partially composed message is not lost on dismiss.
    var composerDraftText = ""
    private(set) var composerAttachments: [TerminalComposerAttachment] = []
    private(set) var isSendingComposedMessage = false
    var composerErrorMessage: String?
    private var linkPreviewRequestGeneration: UInt64 = 0
    @ObservationIgnored private var externalLinkPreviewDownloadTask: Task<URL, Error>?
    @ObservationIgnored private var localLinkPreviewDownloadTask: Task<Int64, Error>?

    private let bridgeClient: SpacesDeviceAPIClient
    /// The one command connection this viewer's requests ride: attach, the state reads, takeover, the
    /// foreground heartbeat, the ownership-sync resize, and every input send. The transport caches its
    /// pinned-TLS connection, so passing this channel to a request is what keeps a cold open to two dials
    /// (this channel and the session stream) instead of one per call, which over a LAN or a tunnel is a
    /// TCP plus TLS handshake each.
    private var commandChannel: SpacesDeviceAPICommandChannel
    @ObservationIgnored private let remoteMediaDownloader: @Sendable (URL, SpacesDeviceTerminalLinkArtifactKind) async throws -> URL
    @ObservationIgnored private let linkPreviewCacheDirectory: URL
    private var remoteClient: TerminalClient
    /// Where this viewer's screen outlives it. The app model owns the store, so a reopen of this same
    /// session finds the screen the previous viewer painted; a caller that passes none (every test that
    /// is not about reopening) gets an empty store of its own and behaves exactly as a first open does.
    @ObservationIgnored private let retainedScreens: TerminalRetainedScreenStore
    private var e2eConfig: SpacesMobileE2EConfig { .shared }
    /// Every connect attempt this viewer currently considers live, keyed by the attempt generation that
    /// identifies it. Membership is what `isCurrentConnect` tests, so retiring an attempt (removing it
    /// here) is what makes its stream's callbacks stale on arrival.
    ///
    /// Ordinarily this holds at most one attempt. Stage 2 ("Device unreachable") is the exception: the
    /// backoff ladder's tick starts a fresh dial alongside a stale one rather than waiting out its
    /// transport budget, so up to `maximumConcurrentUnreachableAttempts` race at once and the first to
    /// deliver a frame wins (see `armUnreachableRedialTick` and `registerLiveStreamFrame`).
    private var connectAttempts: [UInt64: TerminalConnectAttempt] = [:]
    /// The attempt whose stream the viewer is currently reading: the most recent one to install a
    /// handle. During a stage 2 race no attempt has proven itself yet, so this is "the newest installed",
    /// not "the winner"; the winner is settled by the first frame, which retires every other attempt and
    /// leaves exactly one attempt here.
    private var streamAttemptGeneration: UInt64?
    /// Bumped by `registerLiveStreamFrame` for every frame delivered on an attempt that is still live.
    /// Read purely as a change detector: a failure handler suspended in a state read compares it across
    /// its own suspension (see `isConnectFailureOvertaken`), since any frame at all on a live stream is
    /// proof the connection came up while the handler was parked.
    private var liveStreamFrameCount: UInt64 = 0
    /// The ended-session state load `start()` and the ended-state recovery paths run instead of a dial.
    /// Separate from `connectAttempts` because it opens no stream and has no generation of its own.
    private var endedStateTask: Task<Void, Never>?
    /// The stage 2 redial cadence: one sleep on the current ladder rung, then a fresh dial, then re-armed
    /// on the next rung. Non-nil exactly while the tracker is `.unreachable`.
    private var unreachableRedialTask: Task<Void, Never>?
    private var reconnectAttemptGeneration: UInt64 = 0

    // MARK: Connection banner
    //
    // The banner's state machine (`TerminalConnectionStageTracker`) is a pure struct that owns no
    // timers of its own: this model owns every timer around it (the grace task below, the reconnect
    // cadence, the ping-probe deadline) and only ever calls into the tracker, then republishes its two
    // fields into the `@Observable` properties SwiftUI actually watches. See
    // `spacesterminalcore/TerminalConnectionStageTracker.swift` for the state machine itself.
    @ObservationIgnored private var connectionStageTracker = TerminalConnectionStageTracker()
    /// Mirrors `connectionStageTracker.stage`. Kept as its own stored property (rather than computed
    /// from the tracker directly) so SwiftUI's `@Observable` machinery has something to watch: the
    /// tracker is a plain struct, not an observation source.
    private(set) var connectionStage: TerminalConnectionStage = .connected
    /// Mirrors `connectionStageTracker.isBannerVisible`; see `connectionStage`.
    private(set) var isConnectionBannerVisible = false
    /// Bumped on every input send attempted while the banner is visible. Carries no meaning beyond
    /// "something changed": `TerminalDetailView` uses it purely to pulse the banner via `.onChange`, so
    /// typing while disconnected/reconnecting stays visibly acknowledged even though the banner's text
    /// and shape do not otherwise change between attempts.
    private(set) var connectionBannerPulseCount = 0
    /// The caller-owned grace timer `TerminalConnectionStageTracker.graceElapsed()` requires. Non-nil for
    /// at most `TerminalConnectionNotice.bannerGraceSeconds` after the first transient failure in a
    /// losing streak; a later failure while this is already armed does not restart it (see
    /// `armConnectionGraceTaskIfNeeded`), so a string of fast-failing redials cannot keep pushing the
    /// banner's appearance out indefinitely.
    private var connectionGraceTask: Task<Void, Never>?
    /// The single in-flight ping-corroboration probe for a timed-out input send (see
    /// `startInputTimeoutCorroborationProbe`). At most one runs at a time.
    private var inputTimeoutCorroborationProbeTask: Task<Void, Never>?
    private var currentStreamAttempt: TerminalConnectAttempt? { streamAttemptGeneration.flatMap { connectAttempts[$0] } }
    private var streamHandle: SpacesDeviceAPIStreamHandle? { currentStreamAttempt?.handle }
    /// The address `streamHandle`'s live stream actually connected to (see
    /// `SpacesDeviceAPIStreamHandle.host`). `nil` for a backend with no host concept (Demo Mode) or
    /// before any stream has connected; in either case `startInputTimeoutCorroborationProbe` has nothing
    /// to pin the probe to and skips it.
    private var streamConnectedHost: String? { currentStreamAttempt?.connectedHost }
    /// Uptime anchor for this open's `terminal_open_begin`, consumed by `terminal_first_paint`'s
    /// `elapsedMS`. Uptime rather than wall-clock so a device sleep spanning the open cannot inflate the
    /// measured first-paint latency. Set at the top of `start()`.
    private var openBeginUptimeNanoseconds: UInt64?
    /// Runs `battery_sample` on a 60-second cadence while this viewer's detail route is on screen. Started
    /// in `start()`, cancelled in `beginStop()`; `nil` whenever the performance log is disabled, so a
    /// production run without `SPACES_MOBILE_TERMINAL_PERFORMANCE_LOG_PATH`/the DEBUG default configured
    /// never spins up a timer nobody reads.
    private var batterySampleTimerTask: Task<Void, Never>?
    /// Uptime anchor for `keyboard_shift_applied`, armed by `noteKeyboardToggled` (the accessory toolbar's
    /// keyboard toggle) and closed out by the first rendered window the toggle produces
    /// (`noteRenderedViewportChanged`). `nil` whenever no keyboard transition is outstanding, which is
    /// most of the time.
    private var pendingKeyboardToggle: (beginUptimeNanoseconds: UInt64, visible: Bool)?
    /// Only a test overrides this (`connectionBannerGraceSecondsForTesting`), so a suite can drive the
    /// grace period to its boundary instead of waiting out the real one.
    var connectionBannerGraceSecondsForTesting: TimeInterval?
    private var connectionBannerGraceSeconds: TimeInterval { connectionBannerGraceSecondsForTesting ?? TerminalConnectionNotice.bannerGraceSeconds }
    /// Deadline for the input-timeout ping-corroboration probe. Only a test overrides it
    /// (`inputTimeoutCorroborationProbeTimeoutForTesting`).
    private static let defaultInputTimeoutCorroborationProbeTimeout: Duration = .seconds(2)
    var inputTimeoutCorroborationProbeTimeoutForTesting: Duration?
    private var inputTimeoutCorroborationProbeTimeout: Duration {
        inputTimeoutCorroborationProbeTimeoutForTesting ?? Self.defaultInputTimeoutCorroborationProbeTimeout
    }
    /// Set on every `scheduleReconnect(after:)` call, so a test can observe the delay the next redial was
    /// actually armed with (e.g. distinguishing the stage 2 ladder's first rung from its second) without
    /// a seam that lets it drive the delay itself.
    private(set) var lastScheduledReconnectDelayForTesting: Duration?
    /// How many schedules `lastScheduledReconnectDelayForTesting` has recorded. The open's own connect is
    /// armed through the same scheduler at no delay, so a delay read after `start()` can be that zero
    /// rather than the redial a test means to measure: counting the schedules is what lets the test wait
    /// for its own one instead of for a value that is already there.
    private(set) var scheduledReconnectCountForTesting = 0
    /// The clock the foreground-resume gap is measured on. Continuous rather than uptime, because most of
    /// the gap it has to measure is time the device spent asleep, which uptime does not count. Only a test
    /// overrides it (`monotonicNowForTesting`), so a suite can stage a suspension of any length without
    /// waiting one out.
    var monotonicNowForTesting: (@MainActor () -> ContinuousClock.Instant)?
    private var monotonicNow: ContinuousClock.Instant { monotonicNowForTesting?() ?? ContinuousClock.now }
    /// When `prepareForBackgrounding()` armed this detail's foreground evaluation, so the resume behind it
    /// can tell a real suspension from a momentary trip out of `.active`. Read and cleared by that resume.
    private var backgroundedAt: ContinuousClock.Instant?
    /// Whether the stream this detail holds still owes itself a foreground redial: set when a resume
    /// measures a gap long enough to have cost a keepalive, and when a stream ends while the app is away
    /// or while that redial is already waiting. Cleared only by the redial that pays it, and by `stop()`.
    ///
    /// Owed by the viewer rather than by the resume that recorded it, since neither the call nor the
    /// cycle that notices the debt is reliably the one that gets to pay it. A cycle can be resumed more
    /// than once, because an `.inactive` bounce back to `.active` (a Control Center pull, a call banner)
    /// calls `resumeAfterBackgrounding()` again while the first call is still parked on the endpoint
    /// gate. And the app can background again while that same call waits, which arms a fresh cycle whose
    /// own absence may be too short to notice a debt that is still outstanding. Carrying the debt across
    /// both leaves `isCurrentForegroundResume` as the only thing deciding which task dials, and clearing
    /// it at the dial is what keeps that to one redial however often the scene turns over.
    private var isForegroundRedialOwed = false
    /// The connect attempt a foreground resume's redial started. That one dial takes the short
    /// initial-event budget: the shell re-raced this device's addresses moments earlier, so a dial that
    /// has produced no payload within it is on an address that stopped working, and starting over is
    /// worth more than the rest of a cold open's budget. Attempt generations only increase, so this stops
    /// naming anything as soon as the next attempt begins.
    private var foregroundRedialAttemptGeneration: UInt64?
    /// How many connect attempts are live right now. Stage 2 races several at once, so a test that has to
    /// prove a teardown actually retired all of them cannot infer it from the stream cancel count alone:
    /// an attempt that never installed a handle has nothing to cancel.
    var liveConnectAttemptCountForTesting: Int { connectAttempts.count }
    /// Whether the attempt that subscribed has finished installing its stream, which it does on the far
    /// side of `subscribe`'s own suspension: until then this viewer has a subscription the backend has
    /// already recorded but no stream of its own to address, and `tearDownStream(reportingLoss:)` returns
    /// without escalating because there is no attempt to tear down. A test that types into a cold open
    /// waits for this first, so the keystroke it sends is one the model can actually act on rather than
    /// one that lands in that window (issue #709); see `waitForColdOpenToSettle` in
    /// `TerminalViewerModelTests`.
    var hasInstalledStreamForTesting: Bool { streamAttemptGeneration != nil }
    /// Whether an automatic takeover (the open's one-shot, or a reclaim's) is still running, from the
    /// moment `beginAutomaticTakeover` arms it through the confirmation read that settles it. Every state
    /// that run reads applies through the same pipeline a test's own injected state does, so a test that
    /// hands the model an ownership grant waits for this to clear first, or the run's next answer takes
    /// the grant straight back off (issue #720); see `waitForRedialBootstrapToLand` in
    /// `TerminalViewerModelTests`.
    var hasAutomaticTakeoverInFlightForTesting: Bool { automaticTakeoverTask != nil }
    private var bufferedInputText = ""
    private var bufferedInputFlushTask: Task<Void, Never>?
    private let inputSendQueue = TerminalInputSerialQueue()
    private var ownershipSynchronizationTask: Task<Void, Never>?
    private var viewportSize: (columns: Int, rows: Int)?
    /// The exact window `GhosttyRemoteTerminalHostView` last rendered out of `viewportSize`'s grid:
    /// smaller than the grid whenever the software keyboard is up, and shifted down by its row offset
    /// whenever the frame is scrolled back. The jump-to-bottom button places itself against this window
    /// rather than a grid recomputed from columns and rows, so it cannot disagree with the surface while
    /// a retained scrollback offset is in play.
    private(set) var renderedViewportWindow: GhosttyTerminalSnapshotViewport.Window?
    private var lastSentResizeSize: (columns: Int, rows: Int)?
    private var resizeSerial: UInt64 = 0
    private var needsOwnershipSynchronizationAfterCurrentRun = false
    /// True while a takeover attempt's confirmation is outstanding — either the normal in-flight case
    /// or the window where a recovery handler cleared `isBusy` while the attempt was still suspended
    /// awaiting its own response.
    private var isAwaitingTakeoverConfirmation: Bool {
        switch takeoverAttemptState {
        case .awaitingConfirmation, .confirmationPendingAfterRecoveryClearedBusy: true
        case .none, .sendingAfterRecoveryClearedConfirmation: false
        }
    }
    private var isStopping: Bool {
        if case .stopped = runState { return true }
        return false
    }
    private var hasSentStopDetach: Bool { runState == .stopped(detachSent: true) }
    private var runState = TerminalViewerRunState.running
    private var hasAttachedToSession = false
    /// Armed by `connect()`, consumed by `applyReducedState`: see `TerminalReattachCheckAfterReconnect`'s
    /// doc comment for why the reattach decision is settled there rather than fixed to the bootstrap read.
    private var reattachCheckAfterReconnect: TerminalReattachCheckAfterReconnect?
    /// Whether the daemon has broadcast this client's current attachment on the session stream, as opposed
    /// to `hasAttachedToSession`, which an attach the daemon acknowledged also sets. It is the provenance
    /// of that fact, not a second copy of it: `hasAttachedToSession` stays the single attachment fact
    /// everything else reads, the teardown's detach decision included.
    ///
    /// One rule governs it. Only a payload that is evidence about the attachment this client holds now
    /// writes it, which `isAttachmentEvidence` decides: a payload the session stream delivered, naming
    /// this client for the attachment it holds (`attachmentIdentity`) or not naming it at all. Such a payload naming the
    /// attachment arms the flag; such a payload without it clears the flag, and that transition is the
    /// loss `applyReducedState` recovers from by re-attaching. Everything else is silent: a command's own
    /// answer (the attach's, and the takeover's, which is submitted in band on purpose), a direct `.state`
    /// read (whose answer can land ahead of an older stream payload that is still applied after it), and
    /// the backlog the daemon exported for the attachment that is over, which names this client for an
    /// attachment it no longer holds and would otherwise arm the flag just in time for the expiry behind
    /// it in that backlog to read as a fresh loss.
    ///
    /// Because the confirmation belongs to one attachment and must not outlive it and arm a loss against
    /// its replacement, it is cleared, besides by such a payload, wherever that attachment ends: the daemon
    /// stating outright that it is gone (a heartbeat answered `notFound`), and the teardown that ends a
    /// lifecycle.
    ///
    /// It is also what decides whether a connect attaches (`shouldAttachBeforeSubscribing`): an attachment
    /// this flag never confirmed does not survive a redial, since an outage that outlasts the lease leaves
    /// the daemon holding nothing, and with no confirmed attachment the fresh stream's snapshot without
    /// this client would report no loss to recover from.
    private var hasSnapshotConfirmedAttachment: Bool { snapshotConfirmedAttachmentMode != nil }
    /// The confirmation itself: the mode the stream last confirmed this client's attachment in, or `nil`
    /// for no confirmed attachment. The mode is part of the confirmation rather than a fact of its own
    /// because it is what decides whether the recovery re-attaches as a plain viewer or goes on to reclaim
    /// the session, and the client's own live belief about ownership cannot answer that: a direct `.state`
    /// read can observe the post-expiry, ownerless session and clear `isOwner` before the expiry broadcast
    /// that reports the loss arrives, which would leave the owner that just lost its attachment recovering
    /// as a viewer and the terminal ownerless with nothing asking for it.
    private var snapshotConfirmedAttachmentMode: TerminalAttachmentMode?
    /// Which attachment this client currently holds, as the daemon records it: the `connectedAt` its
    /// attachment snapshot carries for this client id. Set with the attachment and cleared with it.
    ///
    /// Identity rather than time. Every attach publishes a fresh `connectedAt` for this client, which the
    /// daemon then carries in every snapshot, so a snapshot naming this client with this value is about
    /// the attachment the model holds now and one naming it with any other value is about an attachment
    /// that is over. Which side mints it depends on the daemon: a headless daemon stores the record this
    /// model sent (`attachingClient()`, `TerminalSessionPersistence.attachClient`), while the macOS daemon
    /// grants the lease itself and publishes its own attach stamp
    /// (`GhosttyEmbeddedSessionHost.attachIdentityStamp`). Reading the value back off the acknowledgement
    /// rather than remembering what was sent is what makes this rule independent of which one answered. Timestamps cannot answer that question: the daemon broadcasts the post-attach state before
    /// it loads the state for the acknowledgement, so the confirming broadcast is stamped at or before the
    /// acknowledgement and no ordering of the two is reliable.
    ///
    /// Read off the acknowledgement rather than assumed from what was sent, because the daemon keeps the
    /// attachment it already has when a re-attach asks for the mode it is already in
    /// (`GhosttyEmbeddedSessionHost.attachClient` applies nothing when the mode is unchanged): the row
    /// keeps its original `connectedAt`, and the acknowledgement is what says so.
    ///
    /// A state rather than an optional, because "no identity" is two different situations and only one of
    /// them may judge a snapshot by client id alone; see `TerminalViewerAttachmentIdentity`.
    private var attachmentIdentity = TerminalViewerAttachmentIdentity.unattached
    /// How many attaches this model has had acknowledged, bumped by `noteAttachmentAcknowledged`. Read
    /// only to date an acknowledgement against a subscription: a `connect` records this counter as it
    /// opens its subscription, and that subscription's initial export may settle an acknowledged
    /// attachment (`canSettleAcknowledgedAttachment`) only while the counter still stands where it did.
    @ObservationIgnored private var attachAcknowledgementCount: UInt64 = 0
    /// `attachAcknowledgementCount` for a test that submits a subscription's first payload directly,
    /// standing in for the stream (see `submitLatestState`'s `attachAcknowledgementsWhenSubscribed`).
    var attachAcknowledgementCountForTesting: UInt64 { attachAcknowledgementCount }
    private var viewerAttachmentLifecycle: UInt64 = 0
    /// `viewerAttachmentLifecycle` at the moment `latestState` last received a payload that actually
    /// contributed a frame (`reduction.frameToApply != nil`), not every `latestState = reduction.storedPayload`
    /// assignment and not the ownership-loss scrub that only clears screen state. A frameless or refused
    /// reduce carries the prior snapshot forward unchanged, so it must not advance this stamp: doing so
    /// would credit the current lifecycle with a snapshot an earlier lifecycle actually produced. A
    /// retained detail's model survives `stop()`/`start()`: `beginStop` bumps the lifecycle but, for a
    /// non-owner, leaves `latestState` holding the previous lifecycle's render snapshot so the retained
    /// view keeps something to draw while stopped. This stamp is how a hold-release decision on restart
    /// can tell that snapshot apart from one the new lifecycle actually produced.
    private var latestStateLifecycle: UInt64 = 0
    /// The render frame this viewer currently displays, quoted to the daemon on the foreground resume so
    /// an unchanged screen costs no frame bytes (see `TerminalHeldFrameIdentity`). Moves only for a
    /// payload whose own render update decoded and was taken onto the screen, the same rule the
    /// reducer's own `retainedFrameOrdering` follows, and for the same reason: a frame the model vetoed
    /// or refused never reached the screen, so claiming it would suppress the very frame that repairs it.
    private var heldFrameIdentity: TerminalHeldFrameIdentity?
    @ObservationIgnored private var viewerAttachmentOperation: ViewerAttachmentOperation?
    private var automaticTakeoverGeneration: UInt64 = 0
    @ObservationIgnored private var automaticTakeoverTask: Task<Void, Never>?
    /// The light/dark appearance the session currently carries — set from the value sent on attach and on
    /// each live push. `sendAppearance` dedupes against it so an unchanged app appearance costs no request;
    /// the daemon would no-op a same-value setAppearance anyway, but skipping it avoids the round-trip.
    private var lastAppearanceSentToSession: ThemeAppearance?
    private var hasAttemptedAutomaticTakeover = false
    /// Whether the takeover attempt that most recently ran ended in a transport failure that never
    /// reached the daemon (`isTransientReconnectError`), as opposed to landing, being refused, or never
    /// having run. Cleared when an attempt starts and set only where that branch is taken, so the
    /// automatic reclaim in `reattachAfterLosingAttachment` can tell an attempt still worth making from
    /// the daemon's own answer.
    private var didLastTakeoverFailTransiently = false
    /// Foreground ownership is decided by one explicit state read after the scene is active. A payload
    /// reduced while iOS still runs the app in the background cannot settle that decision, because its
    /// lease may expire during the rest of the suspension.
    private var isSceneActive: Bool {
        if case .active = sceneState { return true }
        return false
    }
    private var foregroundResumeCycle: UInt64 = 0
    /// The reclaim a dropped attachment leaves this client owing the session: the mode the attachment the
    /// daemon dropped was held in, or `nil` when nothing is owed.
    ///
    /// Every path that learns the daemon dropped an attachment this client had writes it, as it learns it:
    /// the resume's heartbeat answered `notFound`, and a session-stream snapshot that takes a confirmed
    /// attachment away. It is deliberately independent of `isOwner` and of `latestState`, which have both
    /// moved on by the time the recovery finishes — a `.state` read answered after the expiry reports the
    /// ownerless session it left, a takeover by another client reports theirs — and it outlives a
    /// re-attach that fails and the redial behind it, because the recovery is unfinished until ownership
    /// has been settled once.
    ///
    /// `settleExpiredAttachmentReclaimIfPending` is the one place it is read, and it replaces the ordinary
    /// automatic takeover for that decision: the session is taken back only while nothing else owns it, so
    /// a client that took over while this device was away keeps what it took and this device stays a
    /// viewer with the Take Over action. The decision is made once this client holds an attachment again,
    /// since the daemon refuses a takeover from a client with no attachment row, and it spends the
    /// ordinary one-shot either way, so nothing behind it can turn this recovery into the preemption an
    /// open or an ordinary foreground return is allowed.
    ///
    /// It is cleared by that decision, by the teardown that ends a lifecycle, and by a session that ends.
    private var pendingExpiredAttachmentReclaim: TerminalAttachmentMode?
    /// The last `connectedAt` an attach from this model carried, which the next mint is ordered against so
    /// no two attachments of this model's can share one. See `mintAttachmentConnectedAt`.
    private var lastMintedAttachmentConnectedAt: String?
    /// The newest row a stream payload carried for this client that the identity could not judge at the
    /// time: the attachment an acknowledgement still in flight is about, or one from an attachment that has
    /// ended. `armConfirmationFromUnjudgedCandidate` decides which it was, once an acknowledgement names
    /// the attachment this client holds.
    private var unjudgedAttachmentCandidate: (connectedAt: String, mode: TerminalAttachmentMode)?
    /// The owner the daemon named when it answered this client's own attach, read by the reclaim's settle
    /// (`noteOwnerReportedByAttachAcknowledgement`). Cleared with the reclaim it decides and with the
    /// attachment lifecycle, so a later recovery never decides on an answer about an earlier one.
    private var ownerClientIDReportedByAttachAcknowledgement: String?
    /// True while a foreground-ownership evaluation is outstanding for the current
    /// `foregroundResumeCycle`, in either scene state.
    private var isForegroundResumeEvaluationPending: Bool {
        switch sceneState {
        case .active(let resume), .backgrounded(let resume): resume == .pending
        }
    }
    private var sceneState = TerminalViewerSceneState.active(resume: .none)
    private var hasConfirmedOwnerInputReadiness = false
    private var ownerRecoveryGraceDeadline: Date?
    private var ownerRenderEpochState: GhosttyRemoteTerminalOwnerEpoch? { didSet { endClientSelectionNotInShownEpoch() } }
    /// The screen this open painted from `TerminalRetainedScreenStore` before it asked the device
    /// anything (see `paintRetainedScreenIfAvailable`). Deliberately not `ownerRenderEpochState`: this is
    /// a picture of what the app last showed, not a state this lifecycle has confirmed, so every owner
    /// rule that reads `ownerRenderEpochState` (the ownership handshake's own bootstrap paint, the input
    /// readiness gates, `currentOwnerEpoch`, the render mode) must keep reading nil while it is up, and
    /// only the view-facing `ownerRenderEpoch` falls back to it. Cleared the moment a live epoch begins,
    /// the session ends, another client is found to own the session, or the lifecycle stops.
    private var retainedScreenEpochState: GhosttyRemoteTerminalOwnerEpoch?
    /// Reduces incoming payloads off the main actor, in arrival order across every route into this
    /// model: the live subscription, the direct `.state` fetch, and the state a takeover returns. It
    /// owns the reducer, so the render-update baseline and the previous stored payload the next reduce
    /// chains from live there rather than here, and this model only applies what it hands back.
    ///
    /// One instance for the model's whole life, including across `beginStop()`/`start()`: the chain it
    /// holds describes the same session either way, and a reconnect's `initial`/`.state` full frame
    /// reseeds the baseline. `applyReducedState` is what makes a stopped model's pending applies inert.
    @ObservationIgnored private lazy var statePipeline = TerminalRemoteStateReductionPipeline(
        // Every materialized frame is rendered. The mac mirror gates frames against the surface it is
        // resizing underneath; this viewer has no such local surface race — it renders whatever grid the
        // daemon exports and re-measures its own viewport from the frame that arrives.
        //
        // The open hold reads every frame here rather than at apply because this is the last point before
        // the mailbox: ending the hold from here leaves the rest of the open burst still queued, so it
        // collapses onto the frame that ended it instead of painting ahead of it. The release itself
        // still waits for `didSubmit`, below: `shouldUseFrame` runs before this frame's own output has
        // reached the mailbox, and releasing here would risk the mailbox draining an older held frame
        // first.
        //
        // The post-submit release and the frame's own main-actor apply are unordered: the mailbox
        // schedules its drain inside `submit`, before `didSubmit` runs, so for a barrier payload the
        // apply can reach `applyReducedState` before the release does. The apply completes the release
        // itself when the frame it is applying matches the latest reported grid
        // (`releaseForApplyingMatchingFrame`, called from `applyReducedState`), so the first paint never
        // depends on which side wins.
        //
        // One narrow race on this seam is accepted rather than closed. Because this pipeline spans
        // `beginStop()`/`start()`, a payload still draining from the previous lifecycle can mark and
        // release a freshly re-armed hold from the post-submit hook while its apply is rejected as stale,
        // leaving the new lifecycle's first frame unheld. That window is milliseconds wide against an
        // event that occurs once per open, costs at most one transient reflow that the ordinary
        // viewport-report → resize path corrects in the next round trip, and cannot strand the hold.
        shouldUseFrame: { [openScreenHold] frame, _ in
            openScreenHold.noteReducedFrame(frame)
            return true
        }, apply: { [weak self] output in self?.applyReducedState(output) },
        didSubmit: { [openScreenHold, weak self] in
            // Off the main actor (this hook is `@Sendable`, not `@MainActor`; see the pipeline's own doc),
            // so the release itself runs right here, synchronously; only the
            // perf-log emission below hops onto the main actor, and only when this call is the one that
            // actually released the hold (the ordinary case for a non-barrier payload: see the comment
            // above `releaseForApplyingMatchingFrame` for why a barrier can instead win that race there).
            guard let size = openScreenHold.releasePendingAfterSubmit() else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.trace("open_screen_hold_release reason=release_pending_after_submit")
                self.logFirstPaint(holdReleasedBy: "matching_frame", columns: size.columns, rows: size.rows)
            }
        })
    /// The viewer paints once per open, at the phone's grid: see `TerminalViewerOpenScreenHold`.
    @ObservationIgnored private let openScreenHold = TerminalViewerOpenScreenHold()
    /// Bounds the open hold. Armed with the hold and cancelled by whatever releases it.
    @ObservationIgnored private var openScreenHoldTimeoutTask: Task<Void, Never>?
    /// Payloads handed to the pipeline, and how many of those the main actor has accounted for. The
    /// apply mailbox collapses runs of consecutive frames, so one apply stands for itself plus every
    /// submission it superseded; counting that way is what lets `applyLatestState` wait on a payload
    /// that may never apply under its own name. Unobserved on purpose: they change on every payload and
    /// nothing on screen reads them, so observing them would rebuild the terminal's body at the
    /// session's flush rate.
    @ObservationIgnored private var submittedStateCount: UInt64 = 0
    @ObservationIgnored private var appliedStateCount: UInt64 = 0
    /// Each submission belongs to the viewer lifecycle that admitted it. The reducer keeps its baseline
    /// across a stop/start, but an old lifecycle's direct read must not publish into its replacement after
    /// that baseline work completes.
    @ObservationIgnored private var stateSubmissionLifecycles: [UInt64: UInt64] = [:]
    /// The submissions that carry a command's own answer rather than a payload the stream delivered.
    /// `isOutOfBand` cannot stand in for this: a takeover's acknowledgement is deliberately submitted in
    /// band (see `takeOver`), and the attachment rules must still not take a command answer for the
    /// stream's word. Pruned with `stateSubmissionLifecycles`, against the same applied counter.
    @ObservationIgnored private var commandResponseSubmissions: Set<UInt64> = []
    /// Submissions that carried the first payload of a subscription, each against `attachAcknowledgementCount`
    /// as it stood when that subscription was opened. Read back in `applyReducedState` the same way
    /// `commandResponseSubmissions` is: a subscription's first payload is the session's `initial` export,
    /// which `ApplyMailbox.mayCollapse` never collapses, so the output that accounts for such a submission
    /// is that payload's own. The recorded count is what dates the export against the attachment the apply
    /// judges it by: only while the count still stands there is the attachment one the daemon had already
    /// applied when it built that export.
    @ObservationIgnored private var firstSubscriptionPayloadAttachAcknowledgements: [UInt64: UInt64] = [:]
    @ObservationIgnored private var stateApplyWaiters:
        [(target: UInt64, continuation: CheckedContinuation<TerminalRemoteStateReductionOutput, Never>)] = []
    private var reportedOwnerReadyEpochID: String?
    private var reportedOwnerNonblankEpochID: String?
    private var hasRetriedEndedStateAfterStreamClose = false
    /// When the last resync `.state` read was sent, and whether one is still outstanding. Only the resync
    /// route is tracked here: it is the one a failing session can fire per payload, and the pacing below
    /// is what keeps that from becoming one read per payload.
    private var lastRenderUpdateResyncAt: Date?
    private var isRenderUpdateResyncFetchInFlight = false
    /// The one delayed `.state` request owed to a resync the throttle turned away; see
    /// `scheduleTrailingRenderUpdateResync`.
    private var pendingRenderUpdateResyncTask: Task<Void, Never>?
    /// What a landing frame must cover for that delayed request to count as answered. Non-nil exactly
    /// while `pendingRenderUpdateResyncTask` is armed; see `TerminalResyncOwedOrdering` for why a frame
    /// alone is not proof.
    private var owedRenderUpdateResyncOrdering: TerminalResyncOwedOrdering?
    /// How long one resync request paces the next. Only a test overrides it
    /// (`renderUpdateResyncIntervalForTesting`), so a suite can drive the trailing retry to its boundary
    /// instead of waiting out a real second.
    private static let defaultRenderUpdateResyncInterval: TimeInterval = 1
    var renderUpdateResyncIntervalForTesting: TimeInterval?
    private var renderUpdateResyncInterval: TimeInterval { renderUpdateResyncIntervalForTesting ?? Self.defaultRenderUpdateResyncInterval }
    /// Where this client's own replay of the session's history stands: `idle` until something asks for
    /// one, `loading` while a transcript page is fetched and replayed (accumulating the rows a gesture
    /// scrolled meanwhile, and carrying the replay an incremental page appends to), `ready` once the
    /// replay exists, `unavailable` when a replay could not be built at all.
    @ObservationIgnored private var localScrollbackState = LocalScrollbackState.idle {
        // Every load exit moves the state, so this is where a waiting copy or select-all learns the
        // replay changed. The hop lets the exit finish its own bookkeeping before the request
        // re-plans, and keeps a step it starts from nesting inside this observer.
        didSet {
            guard pendingSelectionReplay != nil else { return }
            scheduleSelectionRequestAdvance()
        }
    }
    /// Invalidates in-flight transcript loads. Bumped by every discard, and checked after each suspension
    /// in the loader, so a page fetched for a run, grid, or appearance this viewer has already moved past
    /// is dropped instead of installed.
    @ObservationIgnored private var localScrollbackGeneration: UInt64 = 0
    /// The unstructured task loading the current transcript page, if one is in flight. Cancelled wherever
    /// a load is discarded or superseded, rather than left to the generation check alone: the generation
    /// bump keeps a stale response from installing, but the task itself would otherwise keep the network
    /// read (and, through `[weak self]` resolving late, this model) alive for up to the transcript
    /// timeout with nothing left to do with the result.
    @ObservationIgnored private var localScrollbackLoadTask: Task<Void, Never>?
    /// The task reading the bytes the session printed since the replay last took any in, if one is in
    /// flight. Tracked apart from `localScrollbackLoadTask` because a continuation runs against a replay
    /// that stays `.ready` and scrollable for the whole read (see `loadLocalScrollbackContinuation`),
    /// while every load that task holds owns the replay outright.
    @ObservationIgnored private var localScrollbackContinuationTask: Task<Void, Never>?
    /// The session run the current replay belongs to: the child process that wrote its bytes, which is
    /// what `TerminalSessionRuntimeState.runKey(for:)` reads off a run identity. A relaunch truncates
    /// `output.log`, so a replay armed against the previous run holds bytes that no longer exist; that
    /// process merely exiting writes nothing and truncates nothing, so the replay survives it.
    @ObservationIgnored private var localScrollbackRunKey: String?
    /// The grid the current replay (or the load building one) is armed at, which is the grid the session's
    /// own frames carried when the read went out. A frame at any other grid discards the replay: rows wrap
    /// at the grid they were replayed into, so a rotation, the keyboard, or a split view leaves it
    /// describing a screen that no longer exists.
    @ObservationIgnored private var localScrollbackGrid: TerminalLocalScrollbackGrid?
    /// True once a live frame has landed since the replay last took in transcript bytes, which means the
    /// replay is behind the session and the next gesture pages the missing bytes in before scrolling.
    @ObservationIgnored private var hasLiveFrameSinceLocalScrollbackRead = false
    /// The most recent `outputEndByteOffset` an applied payload carried, tracked apart from `latestState`:
    /// `GhosttyRemoteSessionStatePayload.merged(with:)` takes an incoming update's offset verbatim, nil
    /// included, so a title, attachment, or heartbeat payload (none of which set it) would blank the
    /// merged value right after a real output payload set it. Read only by
    /// `outputCarriesNewLocalScrollbackOutput`.
    @ObservationIgnored private var lastObservedOutputEndByteOffset: Int?
    /// Set by the first read this replay is armed for, so a read that failed is not retried on every frame
    /// the session paints. Cleared by every discard, which is what re-arms the prefetch.
    @ObservationIgnored private var hasAttemptedLocalScrollbackRead = false
    /// The rewind a leave owes a replay it could not rewind itself: the screen went back to the session's
    /// own frames while a load owned where the replay sits (see `leaveLocalScrollMode`). The install that
    /// load lands pays it, and a discard clears it with the replay it belonged to.
    @ObservationIgnored private var isLocalScrollbackRewindPending = false
    /// The locally scrolled screen the view renders instead of the session's live frame. Non-nil exactly
    /// while this client is showing its own replay.
    private var localScrollRender: GhosttyRemoteTerminalOwnerEpoch? { didSet { endClientSelectionNotInShownEpoch() } }
    /// Distinguishes consecutive local frames from each other, so the host view's frame dedupe never drops
    /// a scrolled viewport that happens to match the previous one.
    @ObservationIgnored private var localScrollRevision: UInt64 = 0
    /// The selection this client holds for the terminal, and the touch drag growing it. Never sent to the
    /// session: it is this client's alone, in absolute rows, and the view paints it over whatever frame is
    /// on screen (`GhosttyRemoteTerminalView.clientSelection`).
    @ObservationIgnored private var selectionState = TerminalTouchSelectionState() {
        // Mirrored into the observable property only when it changes: a live frame touches the state on
        // every frame, and republishing an unchanged selection would re-evaluate the view each time.
        didSet { if selectionState.selection != clientSelection { clientSelection = selectionState.selection } }
    }
    private(set) var clientSelection: TerminalAbsoluteSelection?
    /// The recent live frame stamps, which line the replay's rows up with the host's. Fed by every live
    /// frame, and passed to every replay build and append.
    @ObservationIgnored private var liveFrameStamps = TerminalLiveFrameStampRing()
    /// The copy or select-all waiting on the replay, if any.
    @ObservationIgnored private var pendingSelectionReplay: TerminalPendingSelectionReplay?
    /// True when the session painted at least one frame while this client was showing its own replay,
    /// which is what marks the jump-to-bottom control as carrying new output. Cleared with the replay.
    private var hasLiveFrameDuringLocalScroll = false
    /// The path the gesture in motion routes its deltas down, latched once for the whole gesture and
    /// cleared when the next one begins. Nil while nothing has decided yet, which is also how a gesture
    /// that began before any frame existed defers the decision to its first delta.
    @ObservationIgnored private var latchedScrollGestureRouting: ScrollGestureRouting?
    @ObservationIgnored private var localScrollDeltaNormalizer = TerminalScrollDeltaNormalizer()
    /// Set when the gesture in progress was ended by something other than the finger (a keystroke, the
    /// jump-to-bottom control), and cleared when the next gesture begins. While it is set the replay is
    /// held back: a flick interrupted mid-momentum keeps delivering deltas, and painting them would put
    /// the scrolled screen back over the frames the session has moved on to.
    @ObservationIgnored private var isScrollGestureCancelled = false
    @ObservationIgnored private lazy var scrollCoalescer = TerminalScrollCoalescer { [weak self] batch, finish in
        guard let self else {
            finish()
            return
        }
        self.enqueueCoalescedScrollBatch(batch, onFinished: finish)
    }

    private static let inputBatchDelay: Duration = .milliseconds(35)
    private static let inputRequestTimeout: Duration = .seconds(6)
    /// Pasting a multi-MiB image takes meaningfully longer to transmit than interactive text/key input,
    /// so composer image steps use a larger timeout than `inputRequestTimeout`.
    private static let pasteImageRequestTimeout: Duration = .seconds(30)
    private static let stateRequestTimeout: Duration = .seconds(12)
    /// The dial-to-first-payload budget a cold open's subscription gets (see
    /// `SpacesDeviceAPIClient.subscribe`). Sized for a live but slow link: a poor cellular link's TCP
    /// plus TLS handshake and the daemon's first state event have to fit, and the open has nothing else
    /// to fall back on.
    private static let streamInitialEventTimeout: Duration = .seconds(12)
    /// The same budget for a redial made while the device is already reported unreachable. Sized for a
    /// link that has already failed once: the point of the budget here is to stop a dead dial from
    /// occupying one of the two concurrent attempt slots, not to give a struggling link every chance, and
    /// a fresh dial is started on the ladder tick regardless. Four seconds still covers a poor link's
    /// handshake and first payload (measured round trips on the constrained profile are well under a
    /// second), while sitting between the ladder's second and third rungs, so a dial that is going
    /// nowhere is gone before the third tick needs its slot.
    private static let unreachableRedialStreamInitialEventTimeout: Duration = .seconds(4)
    /// The bootstrap read's timeout for a redial made while the device is already reported unreachable,
    /// for the same reason and at the same size as the stream budget above. The read shares this
    /// viewer's serial command channel, so an orphaned one holds the channel (and therefore the next
    /// attempt's own bootstrap read) for its full timeout.
    private static let unreachableRedialStateRequestTimeout: Duration = .seconds(4)
    /// How long the app must have been away before returning to the foreground retires the stream it held
    /// and redials rather than trusting it. The daemon writes a keepalive every
    /// `TerminalStreamLiveness.keepaliveIntervalSeconds`, so a trip shorter than one interval cannot have
    /// cost the stream a single keepalive and the connection is still proving itself; a longer one can
    /// have been a suspension the transport did not survive, which nothing on the socket reports.
    private static let foregroundRedialSuspensionThreshold: Duration = .seconds(TerminalStreamLiveness.keepaliveIntervalSeconds)
    /// How many stage 2 dials may be in flight at once: the stale attempt and the fresh one the ladder
    /// tick started. A third tick retires the oldest rather than letting dials pile up against a device
    /// that is not answering.
    private static let maximumConcurrentUnreachableAttempts = 2
    private static let ownerRecoveryGraceInterval: TimeInterval = 2
    private static let silentReconnectDelay: Duration = .milliseconds(150)
    private static let viewportSyncWaitStep: Duration = .milliseconds(50)
    private static let viewportSyncWaitIterations = 8
    private static let ownershipSyncDebounce: Duration = .milliseconds(120)
    private static let postResizeStateSettleStep: Duration = .milliseconds(50)
    private static let postResizeStateSettleIterations = 6
    /// How long the open hold waits for a frame at this viewer's grid before painting whatever is newest.
    /// The wait it bounds is the ownership-sync resize round trip, so it is that request's own timeout: a
    /// resize that has not been answered by then is not going to produce the frame the hold waits for.
    /// Only a test overrides it (`openScreenHoldTimeoutForTesting`), so a suite can drive the expiry
    /// instead of waiting out the real one.
    private static let defaultOpenScreenHoldTimeout: Duration = inputRequestTimeout
    var openScreenHoldTimeoutForTesting: Duration?
    private var openScreenHoldTimeout: Duration { openScreenHoldTimeoutForTesting ?? Self.defaultOpenScreenHoldTimeout }
    /// Whether the open hold is still waiting for a frame at this viewer's grid. Read by tests, which
    /// assert the release conditions directly rather than inferring them from what happened to paint.
    var isHoldingOpenScreenUpdatesForTesting: Bool { openScreenHold.isHolding }
    /// This viewer's own client record, so a suite can build the attachment snapshot that makes this
    /// viewer the session's owner exactly as the daemon's payload does. `configureOwnerInteractiveForTesting`
    /// cannot stand in for it here: it injects an owner render epoch along with the ownership, and whether
    /// that epoch begins at all is what the open-paint rules are about.
    var remoteClientForTesting: TerminalClient { remoteClient }
    private static let dismissalDetachTimeout: Duration = .seconds(3)
    /// Text-family previews (text/markdown/html) download the whole file into memory-adjacent local
    /// storage before rendering, unlike image/video/PDF which QuickLook streams from disk; this caps
    /// that download so an oversized log file can't stall the preview or balloon device storage.
    private static let textPreviewByteCountLimit: Int64 = 4 * 1024 * 1024

    /// Which step of the composed-send burst (see `enqueueComposedInputSend`) a failure occurred in, so
    /// `finishComposedSend` can surface a message that matches what actually happened rather than always
    /// describing an image failure.
    private enum ComposedSendStep {
        case text
        case image
        case enter
    }

    init(
        session: SpacesDeviceTerminalSessionSummary, settings: SpacesMobileConnectionSettings,
        onAuthenticationRequired: @escaping @MainActor @Sendable (String) -> Void,
        onOpenTerminalDeepLink: @escaping @MainActor @Sendable (SpacesTerminalDeepLink) -> Void,
        awaitForegroundEndpointRefresh: @escaping @MainActor @Sendable () async -> Void = {}, bridgeClient: SpacesDeviceAPIClient? = nil,
        isDemoMode: Bool = false, openSource: String = "list", retainedScreens: TerminalRetainedScreenStore = TerminalRetainedScreenStore(),
        remoteMediaDownloader: @escaping @Sendable (URL, SpacesDeviceTerminalLinkArtifactKind) async throws -> URL = TerminalViewerModel
            .defaultRemoteMediaDownloader, linkPreviewCacheDirectory: URL? = nil,
        openSystemURL: @escaping @MainActor (URL) -> Void = { UIApplication.shared.open($0, options: [:], completionHandler: nil) },
        loopbackForwarding: TerminalLoopbackForwarding = .unavailable
    ) {
        self.loopbackForwarding = loopbackForwarding
        self.openSystemURL = openSystemURL
        self.session = session
        self.settings = settings
        self.isDemoMode = isDemoMode
        self.openSource = openSource
        self.retainedScreens = retainedScreens
        self.onAuthenticationRequired = onAuthenticationRequired
        self.onOpenTerminalDeepLink = onOpenTerminalDeepLink
        self.awaitForegroundEndpointRefresh = awaitForegroundEndpointRefresh
        let resolvedBridgeClient = bridgeClient ?? SpacesDeviceAPIClient(settings: settings, deviceName: UIDevice.current.name)
        self.bridgeClient = resolvedBridgeClient
        commandChannel = resolvedBridgeClient.makeCommandChannel()
        self.remoteMediaDownloader = remoteMediaDownloader
        self.linkPreviewCacheDirectory =
            linkPreviewCacheDirectory
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("SpacesTerminalLinkPreviews", isDirectory: true)
        remoteClient = Self.makeRemoteClient(settings: settings)
        retainedScreens.noteOwnViewerClient(id: remoteClient.id)
    }

    private static func makeRemoteClient(settings: SpacesMobileConnectionSettings) -> TerminalClient {
        TerminalClient(
            kind: .remote,
            identity: TerminalClientIdentity(
                label: UIDevice.current.name, hostName: nil, deviceName: UIDevice.current.name, networkAddress: settings.primaryHost),
            connectedAt: ISO8601DateFormatter().string(from: Date()))
    }

    nonisolated static func defaultRemoteMediaDownloader(_ url: URL, expectedArtifactKind: SpacesDeviceTerminalLinkArtifactKind) async throws -> URL {
        let (downloadedURL, response) = try await URLSession.shared.download(from: url)
        do {
            return try validatedRemoteMediaDownloadURL(downloadedURL, response: response, expectedArtifactKind: expectedArtifactKind, sourceURL: url)
        } catch {
            try? FileManager.default.removeItem(at: downloadedURL)
            throw error
        }
    }

    /// Validates that a downloaded external link actually returned the artifact kind the daemon's resolve
    /// step promised, rather than merely returning some previewable kind. Without this, a URL that
    /// resolved as (say) `.image` but that actually redirects to an HTML sign-in page would pass a looser
    /// "is this any previewable kind" check — text/HTML is itself a previewable kind, since the
    /// classifier covers documents as well as media — and get cached and shown as if it were the image.
    /// If the server reports a generic or plain-text type, the resolved/final URL extension is allowed
    /// to confirm the promised artifact kind; a conflicting specific type such as an HTML sign-in page
    /// still fails before caching.
    nonisolated static func validatedRemoteMediaDownloadURL(
        _ downloadedURL: URL, response: URLResponse, expectedArtifactKind: SpacesDeviceTerminalLinkArtifactKind, sourceURL: URL? = nil
    ) throws -> URL {
        guard response.url?.scheme?.lowercased() == "https" else {
            throw SpacesDeviceAPIClientError.requestFailed("The media link redirected to a non-HTTPS URL.")
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw SpacesDeviceAPIClientError.requestFailed("The media link did not return an HTTP response.")
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw SpacesDeviceAPIClientError.requestFailed("The media link returned HTTP status \(httpResponse.statusCode).")
        }
        let mimeType = httpResponse.mimeType?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            downloadedArtifactKindMatches(
                contentType: mimeType?.isEmpty == false ? mimeType : nil, responseURL: response.url, sourceURL: sourceURL,
                expectedArtifactKind: expectedArtifactKind)
        else { throw SpacesDeviceAPIClientError.requestFailed("The media link did not return \(expectedArtifactKind.previewNoun) content.") }
        return downloadedURL
    }

    private nonisolated static func downloadedArtifactKindMatches(
        contentType: String?, responseURL: URL?, sourceURL: URL?, expectedArtifactKind: SpacesDeviceTerminalLinkArtifactKind
    ) -> Bool {
        let responseKind = contentType.flatMap { SpacesDeviceTerminalLinkClassifier.artifactKind(contentType: $0, pathExtension: nil) }
        if responseKind == expectedArtifactKind { return true }
        guard resolvedExtensionMatchesExpectedArtifactKind(responseURL: responseURL, sourceURL: sourceURL, expectedArtifactKind: expectedArtifactKind)
        else { return false }
        guard let responseKind else { return contentType.map(isGenericDownloadContentType) ?? true }
        return responseKind == .text && Self.isTextFamilyArtifact(expectedArtifactKind)
    }

    private nonisolated static func isGenericDownloadContentType(_ contentType: String) -> Bool {
        let lowercased = contentType.lowercased()
        let baseType = lowercased.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? lowercased
        switch baseType.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "application/octet-stream", "binary/octet-stream", "application/x-download", "application/force-download": return true
        default: return false
        }
    }

    private nonisolated static func resolvedExtensionMatchesExpectedArtifactKind(
        responseURL: URL?, sourceURL: URL?, expectedArtifactKind: SpacesDeviceTerminalLinkArtifactKind
    ) -> Bool {
        [responseURL, sourceURL].contains { url in
            guard let url else { return false }
            return SpacesDeviceTerminalLinkClassifier.artifactKind(contentType: nil, pathExtension: url.pathExtension) == expectedArtifactKind
        }
    }

    var title: String { latestState?.title ?? session.title }
    var renderMode: String { renderModeValue.rawValue }
    /// What the terminal surface draws. The locally scrolled screen while a gesture is driving this
    /// client's own scrollback replay; otherwise the live epoch, and failing that the screen this open
    /// painted from the retained store, which the first live epoch replaces.
    var ownerRenderEpoch: GhosttyRemoteTerminalOwnerEpoch? { localScrollRender ?? ownerRenderEpochState ?? retainedScreenEpochState }
    /// True while the surface is drawing this client's own replay rather than a session frame. The replay
    /// is built from transcript bytes alone, so the cells under a finger are not cells the program drew:
    /// mouse events stay home until the replay is dropped.
    var isShowingLocalScrollFrame: Bool { localScrollRender != nil }
    /// An ended session's frozen final frame, and nil while this client's own replay holds the screen: the
    /// two render states are mutually exclusive.
    ///
    /// The host keeps whatever ended render it is handed and pushes that frame back onto the surface after
    /// a tap's link probe (`reapplyActiveEndedRenderFrameIfNeeded`), which heals the surface on an ended
    /// pane and would repaint the session's final bottom rows over the history a reader is scrolled into.
    /// Publishing nothing leaves the host no frame to reapply. Leaving the replay publishes the ended
    /// render again, and the host paints it as the frame it just became, which is what returns an ended
    /// pane to its final screen (no live epoch ever arrives to do it).
    var endedRender: GhosttyRemoteTerminalEndedRender? {
        guard !isShowingLocalScrollFrame, shouldRenderEndedTerminalSurface, let snapshot = latestState?.renderSnapshot else { return nil }
        return GhosttyRemoteTerminalEndedRender(id: endedRenderID(for: snapshot), snapshot: snapshot)
    }
    /// Whether the rendered frame sits in scrollback rather than at the session's live bottom row, which
    /// is what offers the jump-to-bottom control. The daemon owns the viewport; a frame's own
    /// `scrollbarTotal`/`scrollbarOffset` already say where that viewport sits, so this is derived
    /// client state and never travels on the wire (see `TerminalScrollbackPosition`).
    ///
    /// A local replay answers first and on its own terms: it is this client's screen, held above the
    /// session's frames, so it offers the jump whatever the session's own viewport is doing. That covers an
    /// ended pane, which cannot scroll the session and does scroll a replay.
    ///
    /// Failing that the control follows the session's own viewport, and there it requires this viewer to
    /// be the interactive owner: a non-owner cannot move the session's viewport (`sendScroll` routes only
    /// an owner's gesture to the daemon), so offering a jump would be a dead control.
    var isScrolledIntoScrollback: Bool {
        if isShowingLocalScrollFrame { return true }
        guard isOwner, keepsTerminalInputSurfaceActive, endedRender == nil else { return false }
        return TerminalScrollbackPosition.position(of: latestState?.renderSnapshot).isScrolledIntoScrollback
    }
    /// Whether the session printed while this client sat in its own replay, which is what marks the
    /// jump-to-bottom control: the rows on screen are history and there is something newer below them.
    var hasNewOutputBelowScrollback: Bool { isShowingLocalScrollFrame && hasLiveFrameDuringLocalScroll }
    var latestScreenStateRevision: UInt64? { latestState?.screenStateRevision }
    var snapshotText: String? { latestState?.renderText }
    var renderStateKey: String {
        if let ownerRenderEpoch { return "owner|\(ownerRenderEpoch.id)" }
        if let endedRender { return "ended|\(endedRender.id)" }
        return "status"
    }
    /// A retained screen counts: it is on the surface from `start()`, before this open knows who owns the
    /// session, and the view mounts the surface on exactly this.
    var showsTerminalSurface: Bool { isOwner || ownerRenderEpoch != nil || endedRender != nil }
    var shouldPresentLiveSurface: Bool { showsTerminalSurface }
    /// Whether a painted screen is on view rather than the "Preparing terminal…" placeholder. An owner
    /// mounts the surface before its first frame paints (the open hold withholds it), so this, not
    /// `showsTerminalSurface`, is when a visit to the terminal can begin.
    var showsRenderedContent: Bool { ownerRenderEpoch != nil || endedRender != nil }
    var visibleText: String {
        if shouldRenderEndedTerminalSurface, let snapshotText = latestState?.renderText { return snapshotText }
        if isSessionUnavailable { return "This terminal session is no longer available.\nReturn to Terminals to open the current live session." }
        if renderModeValue == .ended {
            // A failed shell awaiting its replacement is not an ended session yet, so it keeps the
            // screen's neutral loading text rather than reporting an end that is about to be undone.
            return isHoldingFailedState ? "Preparing terminal…" : "This terminal session ended before a final render was available."
        }
        if renderModeValue == .ownerBootstrapping { return "Preparing terminal…" }
        if isStartingState { return "Preparing terminal…" }
        if isTakingOver { return "Attempting takeover…" }
        guard activeOwnerAttachment != nil else { return "This terminal has no active owner.\nTake over to start typing." }
        let ownerLabel = activeOwnerDisplayLabel ?? "another client"
        return "Live terminal rendering is limited to the active owner.\nCurrent owner: \(ownerLabel)"
    }
    var attachmentSnapshot: TerminalSessionAttachmentSnapshot { latestState?.attachmentSnapshot ?? session.attachmentSnapshot }
    var isOwner: Bool { !isEndedState && activeOwnerClientID == remoteClient.id }
    var isOwnershipSynchronizationPending: Bool { isOwnershipSynchronizationScheduled || isSynchronizingOwnership }
    var phase: TerminalViewerPhase {
        if isSessionUnavailable { return .unavailable }
        if isEndedState { return .ended }
        if isConnecting { return .connecting(owner: isOwner) }
        if isOwner {
            if isBusy { return .ownerBusy }
            if isOwnershipSynchronizationPending { return .ownerSynchronizing }
            return .ownerInteractive
        }
        if isStartingState { return .starting }
        if isAwaitingTakeoverConfirmation || isBusy || isOwnershipSynchronizationPending { return .takingOver }
        return .viewingOtherOwner
    }
    var isTakingOver: Bool { phase == .takingOver }
    var acceptsInput: Bool { phase == .ownerInteractive }
    var keepsTerminalInputSurfaceActive: Bool {
        switch phase {
        case .ownerInteractive, .ownerBusy, .ownerSynchronizing: true
        case .unavailable, .ended, .starting, .connecting, .takingOver, .viewingOtherOwner: false
        }
    }
    var showsTakeOverAction: Bool { !isDemoMode && phase == .viewingOtherOwner }
    var isPreparingInput: Bool {
        switch phase {
        case .connecting(owner: true), .ownerBusy: return true
        case .ownerInteractive, .ownerSynchronizing: return ownerRenderEpochState == nil || !isInputSurfaceReady
        case .unavailable, .ended, .starting, .connecting(owner: false), .takingOver, .viewingOtherOwner: return false
        }
    }
    var viewportColumns: Int? { viewportSize?.columns }
    var viewportRows: Int? { viewportSize?.rows }
    var lastSentResizeColumns: Int? { lastSentResizeSize?.columns }
    var lastSentResizeRows: Int? { lastSentResizeSize?.rows }
    var runtimeColumns: Int? { latestState?.runtimeState?.columns }
    var runtimeRows: Int? { latestState?.runtimeState?.rows }
    var snapshotColumns: Int? { latestState?.renderSnapshot?.columns }
    var snapshotRows: Int? { latestState?.renderSnapshot?.rows }

    func start() {
        guard connectAttempts.isEmpty, endedStateTask == nil else { return }
        // The earliest point in a genuine open with the session id already known: `start()` runs exactly
        // once per open (guarded above, and re-armed by `beginStop()` on a retained detail's next open),
        // synchronously from `TerminalDetailView`'s `.task`. Uptime, not wall-clock, so `terminal_first_paint`'s
        // elapsedMS is not inflated by a device sleep spanning the open.
        openBeginUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        var openBeginAttributes = DevicePerformanceLog.batteryAttributes()
        openBeginAttributes["source"] = openSource
        logPerformanceEvent(name: "terminal_open_begin", attributes: openBeginAttributes)
        startBatterySampleTimerIfNeeded()
        if hasSentStopDetach {
            // A retained navigation destination can disappear with its tab and later reappear. Give
            // that new lifecycle its own channel and client identity so the prior stop task cannot
            // close or detach the new stream.
            commandChannel = bridgeClient.makeCommandChannel()
            remoteClient = Self.makeRemoteClient(settings: settings)
            retainedScreens.noteOwnViewerClient(id: remoteClient.id)
        }
        runState = .running
        isSessionUnavailable = false
        hasAttemptedAutomaticTakeover = false
        hasRetriedEndedStateAfterStreamClose = false
        trace("start")
        if isEndedState {
            endedStateTask = Task { [weak self] in await self?.loadEndedState() }
            return
        }
        // A screen the app already has beats waiting for one: the retained paint goes up now, and the hold
        // is not armed at all, because the hold exists to keep an unwanted grid off an empty screen and
        // this screen is not empty. Without one, the open holds its first paint.
        if !paintRetainedScreenIfAvailable() { beginOpenScreenHold() }
        scheduleReconnect(after: .zero)
    }

    /// Paints the screen this session last showed on this device, from `TerminalRetainedScreenStore`,
    /// before any request goes out. Answers whether it painted.
    ///
    /// This is a paint and nothing else. `latestState` stays nil until the bootstrap read lands, so the
    /// reduction chain, the delta baseline, the ownership decision and the open hold's own rules all
    /// begin this open with no more knowledge than they had before: the screen is simply not blank while
    /// they do. The retained screen is at the grid it was captured at; when the live state arrives at
    /// this phone's grid it replaces this paint through the ordinary apply path, and the one correction
    /// that follows a grid change is accepted as the price of showing something immediately. A session
    /// that turns out to have ended, or to be owned by another client, is corrected the same way.
    private func paintRetainedScreenIfAvailable() -> Bool {
        // Demo Mode serves a recorded transcript through the read-only ended-surface path and never owns
        // a session, so it never retains a screen and never has one to bring back; an ended session
        // paints its own final transcript. A live epoch already on the surface (a start() that follows
        // one without a stop in between) is a screen the session itself reported, which nothing from
        // memory should displace.
        guard !isDemoMode, !isEndedState, ownerRenderEpochState == nil else { return false }
        guard let retained = retainedScreens.entry(forSessionID: session.id) else { return false }
        retainedScreenEpochState = GhosttyRemoteTerminalOwnerEpoch(
            sessionID: session.id, id: retained.epochID, ownerEpoch: retained.ownerEpoch, bootstrapSnapshot: retained.snapshot)
        trace("retained_screen_paint columns=\(retained.columns) rows=\(retained.rows)")
        logFirstPaint(holdReleasedBy: "retained_frame", columns: retained.columns, rows: retained.rows)
        return true
    }

    /// Takes the retained screen off the surface, for the transitions that replace it with something the
    /// session actually reports: a live owner frame, the ended transcript, or the status text a session
    /// another client owns shows instead of a screen.
    private func clearRetainedScreenPaint() {
        guard retainedScreenEpochState != nil else { return }
        retainedScreenEpochState = nil
        trace("retained_screen_paint_cleared")
    }

    /// Arms the 60-second `battery_sample` cadence for as long as this detail stays open (cancelled by
    /// `beginStop()`). Skipped entirely when the performance log is disabled, so a production run without
    /// the DEBUG default configured never has a timer running for nobody to read.
    private func startBatterySampleTimerIfNeeded() {
        guard SpacesDeviceTerminalPerformanceLogger.isEnabled() else { return }
        batterySampleTimerTask?.cancel()
        batterySampleTimerTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                DevicePerformanceLog.emitBatterySample()
            }
        }
    }

    /// Called when the user taps the accessory toolbar's keyboard toggle. Arms `keyboard_shift_applied`'s
    /// anchor: the keyboard never resizes the session, so what follows a toggle is the terminal surface
    /// re-cropping the grid it already holds into the area the keyboard leaves, and the first rendered
    /// window that produces closes the measurement out.
    ///
    /// The anchor is the toggle, not `keyboardWillShow`/`keyboardWillHide`: the re-crop runs inside UIKit's
    /// keyboard layout pass, ahead of those notifications, so a notification anchor would arm after the
    /// shift and close on the next transition's shift.
    func noteKeyboardToggled(visible: Bool) {
        var attributes = DevicePerformanceLog.batteryAttributes()
        attributes["visible"] = visible ? "1" : "0"
        logPerformanceEvent(name: "keyboard_toggle", attributes: attributes)
        pendingKeyboardToggle = (beginUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds, visible: visible)
    }

    /// Called from the terminal surface's layout and crop pass with the exact window it rendered out of
    /// the session's grid.
    ///
    /// Two jobs. It is where the jump-to-bottom button learns what is actually on screen. And it closes out
    /// a pending keyboard toggle with `keyboard_shift_applied`, whose elapsed time is the whole cost of a
    /// keyboard transition for the terminal: no resize goes out, so there is no round trip, no full frame,
    /// and no reflow for other clients to wait on. The toggle is anchored at the user's tap rather than a
    /// keyboard notification because the re-crop precedes the notifications (see `noteKeyboardToggled`).
    func noteRenderedViewportChanged(window: GhosttyTerminalSnapshotViewport.Window) {
        renderedViewportWindow = window
        guard let toggle = pendingKeyboardToggle else { return }
        pendingKeyboardToggle = nil
        logPerformanceEvent(
            name: "keyboard_shift_applied", elapsedMS: DevicePerformanceLog.elapsedMS(sinceUptimeNanoseconds: toggle.beginUptimeNanoseconds),
            attributes: [
                "offset_rows": String(window.rowOffset), "visible_rows": String(window.rows),
                "columns": String(viewportSize?.columns ?? window.columns), "rows": String(viewportSize?.rows ?? window.rows),
                "visible": toggle.visible ? "1" : "0",
            ])
    }

    /// Holds this viewer's screen updates until a frame at its own grid has reduced, so opening a
    /// terminal paints once, already at the phone's size, instead of painting the daemon's grid and
    /// repainting after the ownership-sync resize round trip.
    ///
    /// Only the paint waits. Every payload still reduces in order, and every reason that carries a state
    /// transition still applies as it arrives (see `TerminalRemoteStateReductionPipeline`), so ownership,
    /// runtime state and the ended transition keep up with the session while the screen waits.
    ///
    /// Demo Mode never holds: it takes no ownership, so it issues no resize and the recorded frame it
    /// serves for the reported viewport is the only frame it will ever paint.
    private func beginOpenScreenHold() {
        guard !isDemoMode, !isEndedState else { return }
        guard !openScreenHold.isHolding else { return }
        let pipeline = statePipeline
        // Weakly, because the pipeline's own `shouldUseFrame` holds the box: a strong capture here would
        // make the two retain each other for as long as the hold is armed, outliving the model that owns
        // them if it is torn down before anything releases the hold.
        openScreenHold.begin(viewport: viewportSize) { [weak pipeline] in pipeline?.setHoldsScreenUpdates(false) }
        pipeline.setHoldsScreenUpdates(true)
        trace("open_screen_hold_begin viewport=\(traceSize(columns: viewportSize?.columns, rows: viewportSize?.rows))")
        openScreenHoldTimeoutTask?.cancel()
        // One bound for the whole open rather than one per viewport report: the reports all land inside
        // the first second, so restarting this with each of them would only ever move the deadline by
        // less than it already allows, at the cost of a second thing to reason about.
        let timeout = openScreenHoldTimeout
        openScreenHoldTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self else { return }
            releaseOpenScreenHold(reason: "timeout")
            paintFirstScreenAfterOpenScreenHoldRelease()
        }
    }

    /// Ends the open hold and the timeout that bounds it. Idempotent, and safe to call after the reduce
    /// loop has already ended the hold by matching a frame: the timer still has to be retired there. Logs
    /// `terminal_first_paint` when this call is what ended a still-armed hold, except for `"stop"`: that
    /// reason means the viewer left before any paint, so there is no first paint to report.
    private func releaseOpenScreenHold(reason: String) {
        guard openScreenHoldTimeoutTask != nil || openScreenHold.isHolding else { return }
        cancelOpenScreenHoldTimers()
        let released = openScreenHold.end()
        trace("open_screen_hold_release reason=\(reason)")
        if released, reason != "stop" { logFirstPaint(holdReleasedBy: reason, columns: viewportSize?.columns, rows: viewportSize?.rows) }
    }

    /// Paints the screen the first-paint gate suppressed, once the hold that suppressed it is over.
    ///
    /// A payload whose reason is a barrier applies even while the pipeline holds its screen updates, so
    /// its frame is consumed by the apply the gate refused to paint from and is left queued nowhere. When
    /// the hold then ends on something other than a newly reduced frame — the surface reporting a grid the
    /// stored screen already matches, or the bounded wait expiring — nothing is left to wake the screen,
    /// and a quiet session would sit on its preparing state until a payload that may never come. The
    /// stored state is that frame, so this paints from it, and when there is no usable one the ownership
    /// handshake runs again and its own bootstrap read fetches one.
    ///
    /// Runs as its own main-actor task so it lands after the drain the release just triggered: when that
    /// drain painted, there is an owner render epoch by the time this reads one and it does nothing.
    private func paintFirstScreenAfterOpenScreenHoldRelease() {
        Task { @MainActor [weak self] in
            guard let self, !openScreenHold.isHolding, ownerRenderEpochState == nil, isOwner, !isEndedState else { return }
            // The timeout release (the other caller of this method) ends the hold without regard to
            // `latestState` at all, so a retained detail's leftover snapshot from a previous
            // `stop()`/`start()` lifecycle can still be sitting here and coincidentally match this
            // lifecycle's reported grid. Painting from it would draw a frame this restarted subscription
            // never produced, so the lifecycle stamp gates this the same way it gates the hold release.
            if latestStateLifecycle == viewerAttachmentLifecycle, let latestState, latestState.renderSnapshot != nil,
                matchesReportedViewport(latestState)
            {
                trace("open_screen_paint_from_stored_state")
                beginOwnerRenderEpoch(from: latestState)
                return
            }
            trace("open_screen_bootstrap_after_release")
            scheduleOwnershipSynchronization()
        }
    }

    private func cancelOpenScreenHoldTimers() {
        openScreenHoldTimeoutTask?.cancel()
        openScreenHoldTimeoutTask = nil
    }

    /// Releases the open hold once nothing can produce the frame it waits for: an ended session paints
    /// its final transcript, and a session another client owns exports its owner's grid and will never
    /// answer a resize from here. Called after `attemptAutomaticTakeoverIfNeeded`, so a viewer that is
    /// about to take the session over is still counted as an owner-to-be rather than released early.
    private func releaseOpenScreenHoldIfNoViewportFrameIsComing() {
        guard openScreenHold.isHolding else { return }
        if isEndedState {
            releaseOpenScreenHold(reason: "session_ended")
            return
        }
        guard !isOwner else { return }
        guard !isBusy, !isAwaitingTakeoverConfirmation, automaticTakeoverTask == nil else { return }
        releaseOpenScreenHold(reason: "not_owner")
    }

    /// Ends the open hold when the ownership handshake settled without producing a frame at this viewer's
    /// grid. True when this call is what ended it.
    @discardableResult private func releaseOpenScreenHoldIfTheHandshakeProducedNoFrame() -> Bool {
        guard openScreenHold.releaseIfNoMatchingFrameArrived() else { return false }
        cancelOpenScreenHoldTimers()
        trace("open_screen_hold_release reason=handshake_without_frame")
        logFirstPaint(holdReleasedBy: "handshake_without_frame", columns: viewportSize?.columns, rows: viewportSize?.rows)
        return true
    }

    /// Whether `payload`'s screen is at the grid this viewer reported, which is the frame the open hold
    /// waits for. A viewer that has not measured its surface yet has no grid to match, so nothing does.
    private func matchesReportedViewport(_ payload: GhosttyRemoteSessionStatePayload) -> Bool {
        guard let viewportSize, let snapshot = payload.renderSnapshot else { return false }
        return snapshot.columns == viewportSize.columns && snapshot.rows == viewportSize.rows
    }

    /// Arms the one foreground ownership evaluation for a detail that stays open while iOS suspends the
    /// app, and records the moment the app left. State that arrives before the next `.active` is not
    /// authoritative for that evaluation.
    func prepareForBackgrounding() {
        guard armForegroundResumeEvaluation(traceEvent: "background_arm_foreground_state_evaluation") else { return }
        backgroundedAt = monotonicNow
    }

    /// Arms the same evaluation for a detail that mounts behind a scene that is not active (an app
    /// switcher swipe, a call banner over the open), and records no absence, because there is none: the
    /// app is on screen and nothing has suspended it, so the stream is as live as any foreground stream
    /// and a loss it takes is the ordinary outage rather than the foreground redial's.
    func noteMountedWhileSceneInactive() { _ = armForegroundResumeEvaluation(traceEvent: "inactive_mount_arm_foreground_state_evaluation") }

    /// Closes automatic takeover and opens a fresh evaluation cycle, which is the whole of what both
    /// arming paths share. Answers whether it armed, since a stopped or ended detail arms nothing.
    private func armForegroundResumeEvaluation(traceEvent: String) -> Bool {
        guard !isStopping, !isEndedState else { return false }
        cancelAutomaticTakeover()
        foregroundResumeCycle &+= 1
        sceneState = .backgrounded(resume: .pending)
        trace("\(traceEvent) cycle=\(foregroundResumeCycle)")
        return true
    }

    /// Evaluates the ownership result associated with the foreground resume, and, when the app was really
    /// suspended, redials the stream first.
    ///
    /// The daemon may have expired this device's remote-client lease while the app was away, so this
    /// always reads state after the scene is active instead of trusting background work.
    func resumeAfterBackgrounding() {
        guard !isStopping, !isEndedState else { return }
        let needsForegroundEvaluation = isForegroundResumeEvaluationPending || !isSceneActive
        sceneState = isForegroundResumeEvaluationPending ? .active(resume: .pending) : .active(resume: .none)
        guard needsForegroundEvaluation else { return }
        if !isForegroundResumeEvaluationPending {
            foregroundResumeCycle &+= 1
            sceneState = .active(resume: .pending)
            trace("foreground_arm_remounted_state_evaluation cycle=\(foregroundResumeCycle)")
        }
        // A stream held across a suspension long enough to have missed a keepalive is not one this viewer
        // can tell apart from a dead one, so it is redialed at once rather than left to its own watchdog,
        // which would leave the returning user waiting. Anything shorter kept a keepalive flowing, so the
        // stream is live and replacing it would throw a working connection away.
        if backgroundedAt.map({ monotonicNow - $0 > Self.foregroundRedialSuspensionThreshold }) ?? false { isForegroundRedialOwed = true }
        backgroundedAt = nil
        let resumeCycle = foregroundResumeCycle
        let lifecycle = viewerAttachmentLifecycle
        let clientID = remoteClient.id
        Task { [weak self] in
            guard let self else { return }
            guard self.isCurrentForegroundResume(lifecycle: lifecycle, clientID: clientID, resumeCycle: resumeCycle) else { return }
            let isCurrent = { self.isCurrentForegroundResume(lifecycle: lifecycle, clientID: clientID, resumeCycle: resumeCycle) }
            if self.isForegroundRedialOwed {
                await self.awaitForegroundEndpointRefresh()
                guard isCurrent() else { return }
                // Re-read on the far side of the gate: several tasks can be waiting on it, and clearing
                // the debt here is what makes the first one through the only one that dials.
                if self.isForegroundRedialOwed {
                    self.isForegroundRedialOwed = false
                    self.redialAfterSuspension()
                }
            }
            // The heartbeat is this resume's state read. It renews the lease and answers with the session's
            // state, quoting the frame this viewer already displays so a screen that did not change while
            // the app was away comes back as metadata with no render update at all: one round trip, no
            // frame bytes. Only the two responses that carry no state fall through to a separate read
            // below: a lease the daemon expired while the app was away, and a session that has exited.
            var heartbeatState: GhosttyRemoteSessionStatePayload?
            var hasLiveAttachment = true
            // Set by the two heartbeat failures that carry on below: their responses carry no state at all,
            // so the resume still owes itself a read.
            var needsFollowUpStateRead = false
            self.trace(
                "fetch_state_begin timeout_ms=\(Self.traceDurationMilliseconds(Self.stateRequestTimeout)) reason=\(Self.foregroundResumeStateReason)")
            self.logPerformanceEvent(name: "explicit_state_refresh_begin", attributes: ["reason": Self.foregroundResumeStateReason])
            let readStartedAt = Date()
            let appliedGenerationBeforeRead = self.appliedStateCount
            do {
                heartbeatState = try await self.bridgeClient.heartbeat(
                    sessionID: self.session.id, clientID: self.remoteClient.id, heldFrame: self.heldFrameIdentity, timeout: Self.stateRequestTimeout,
                    commandChannel: self.commandChannel)
                self.trace("foreground_resume_heartbeat_success cycle=\(resumeCycle) state=\(heartbeatState == nil ? 0 : 1)")
            } catch {
                self.logForegroundResumeStateReadFailure(startedAt: readStartedAt)
                needsFollowUpStateRead = true
                if Self.isAttachmentNotFound(error) {
                    guard isCurrent() else { return }
                    // The attachment the daemon dropped was this session's owner attachment if either the
                    // stream confirmed it as one or this client still holds ownership, which is what says
                    // whether the recovery below owes the session a reclaim or comes back a plain viewer.
                    self.noteExpiredAttachment(droppedMode: self.snapshotConfirmedAttachmentMode == .owner || self.isOwner ? .owner : .viewer)
                    self.hasAttachedToSession = false
                    // The daemon has just said this client holds no attachment, which retires the
                    // confirmation the stream published for the attachment that is now gone. Left standing,
                    // a snapshot captured before the re-attach below (the expiry's own broadcast, or a
                    // reconnect's) would arrive against it and read as a second loss, sending a `.viewer`
                    // attach that can demote the owner this resume is in the middle of restoring, with the
                    // one automatic takeover already spent.
                    self.snapshotConfirmedAttachmentMode = nil
                    self.noteAttachmentDropped()
                    do {
                        try await self.attachViewerForCurrentLifecycle()
                        self.trace("foreground_resume_attach_success cycle=\(resumeCycle)")
                    } catch {
                        // Nothing was recovered, and the state this resume owes itself cannot be read for a
                        // client the daemon does not know about. Hand recovery to the model's one redial
                        // path, exactly as `reattachAfterLosingAttachment` does when its own attach fails:
                        // the connect bootstrap behind it attaches again and settles ownership on the state
                        // it reads. The reclaim intent is left standing, so that decision, whenever it
                        // lands, is still this recovery's: ownerless only, never a preemption.
                        self.finishForegroundStateEvaluation(resumeCycle: resumeCycle, acceptedState: nil)
                        self.scheduleReconnect(after: self.shouldReconnectSilently ? Self.silentReconnectDelay : .seconds(1))
                        return
                    }
                } else if Self.isTerminalNoLongerLiveError(error) {
                    hasLiveAttachment = false
                    self.hasAttachedToSession = false
                    self.noteAttachmentDropped()
                    self.trace("foreground_resume_heartbeat_terminal_not_running cycle=\(resumeCycle)")
                } else {
                    _ = self.handleAuthenticationFailure(error)
                    self.finishForegroundStateEvaluation(resumeCycle: resumeCycle, acceptedState: nil)
                    return
                }
            }
            guard isCurrent() else { return }
            if hasLiveAttachment { self.hasAttachedToSession = true }
            let refreshOutcome: StateRefreshOutcome
            if needsFollowUpStateRead {
                refreshOutcome = await self.refreshLatestStateOutcome(
                    timeout: Self.stateRequestTimeout, ignoreTransientTimeout: true, reason: Self.foregroundResumeStateReason, lifecycle: lifecycle,
                    clientID: clientID, isCurrent: isCurrent)
            } else if let heartbeatState {
                refreshOutcome = await self.applyOutOfBandState(
                    heartbeatState, reason: Self.foregroundResumeStateReason, startedAt: readStartedAt,
                    appliedGenerationBeforeFetch: appliedGenerationBeforeRead, applyToLatestState: true, refreshLifecycle: lifecycle,
                    refreshIsCurrent: { self.isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) && isCurrent() })
            } else {
                // The daemon renewed the lease but could not read the session's state, which is the one
                // failure a repeat of the same question cannot answer differently.
                //
                // The wire version gate (`SpacesWireProtocol`, exact match at pairing and on every daemon
                // status check) means a compatible daemon always answers a successful heartbeat with
                // state, so an ok reply without state is not a version skew to fall back from: the
                // evaluation reports unavailable and no second read is made.
                self.logForegroundResumeStateReadFailure(startedAt: readStartedAt)
                refreshOutcome = .unavailable
            }
            let acceptedState: GhosttyRemoteSessionStatePayload?
            switch refreshOutcome {
            case .accepted(let payload), .superseded(let payload): acceptedState = payload
            case .unavailable: acceptedState = nil
            }
            self.finishForegroundStateEvaluation(resumeCycle: resumeCycle, acceptedState: acceptedState)
        }
    }

    /// Retires the stream held across the suspension and dials a fresh one at once, which is exactly what
    /// re-entering the view does. Nothing reports the held stream as lost: `scheduleReconnect` retires
    /// attempts without routing them through `handleDisconnect`, so no banner is raised and the screen the
    /// session last painted stays on the surface until the new stream's first frame replaces it.
    ///
    /// Issued ahead of the heartbeat the resume goes on to send, so frames flow as soon as the redial
    /// lands. It also keeps the attach ordering the model relies on: this viewer's command channel carries
    /// one round trip at a time, so the redial's own attach (which it makes only for an attachment no
    /// stream ever confirmed) is answered before the heartbeat asks after the lease, and the heartbeat's
    /// own `notFound` recovery joins that attach through `attachViewerForCurrentLifecycle` rather than
    /// sending a second one.
    private func redialAfterSuspension() {
        scheduleReconnect(after: .zero)
        // Read after the schedule: `beginConnectAttempt` mints the generation this names.
        foregroundRedialAttemptGeneration = reconnectAttemptGeneration
        trace("foreground_redial_after_suspension generation=\(reconnectAttemptGeneration)")
    }

    /// Whether this stream loss belongs to the foreground redial instead of the ordinary reconnect, which
    /// is true for any retryable loss taken while the app is away, and for one taken while a redial is
    /// already owed. Records the debt and reports it handled.
    ///
    /// A suspension longer than the stream's silence timeout ends the subscription from the client's own
    /// watchdog, and that can land before the scene's `.active` handlers run. Left to the ordinary path,
    /// the loss would dial against the endpoint the shell is about to re-race, making a second dial out of
    /// the one the resume deliberately holds behind the gate, and would arm the reconnect banner's grace
    /// timer, putting "Reconnecting..." on screen for a foreground refresh over a second long. The
    /// suspension's redial is the single owner of that dial, so the loss is recorded as a debt and
    /// nothing else is started for it: the banner is still armed normally by that redial's own failure,
    /// and a stall with no backgrounding in it takes the ordinary path untouched.
    ///
    /// Being away is the whole of the rule, with no gap test of its own, because the gap at the moment the
    /// loss arrives says nothing about the absence it belongs to: a stream can end in the first second
    /// after `.background` and the app then stay suspended for minutes, and dialing that loss on the
    /// ordinary path would leave an attempt that wakes with the app, reads the resolver the shell is
    /// about to reset, and arms the banner clock for a refresh the user asked for by coming back. The
    /// debt the loss records is what makes the resume dial it: the resume dials on the debt alone, so an
    /// absence too short to have cost a keepalive still replaces a stream that provably ended.
    ///
    /// A loss with no backgrounding behind it keeps the ordinary reconnect and its banner untouched:
    /// that is the outage a user is sitting in front of, and it is reported as one.
    ///
    /// Only a loss the model already treats as retryable defers. Anything else (a revoked pairing, a
    /// session that is gone) is a verdict the resume must not swallow.
    private func deferStreamLossToForegroundRedial(_ error: (any Error)?) -> Bool {
        guard error.map({ Self.isTransientReconnectError($0) }) ?? true else { return false }
        let isAway = backgroundedAt != nil
        guard isForegroundRedialOwed || isAway else { return false }
        isForegroundRedialOwed = true
        trace("stream_loss_deferred_to_foreground_redial away=\(isAway ? 1 : 0)")
        return true
    }

    /// The reason attribute every performance event this resume's state read emits is stamped with. The
    /// baseline lane settles the background metric on the `explicit_state_refresh_end` that carries it.
    private static let foregroundResumeStateReason = "foreground_resume"

    /// Closes the `explicit_state_refresh_begin` the resume opened when its heartbeat came back without
    /// state, so the begin/end pairing holds whether the resume ends here or applies a payload.
    private func logForegroundResumeStateReadFailure(startedAt: Date) {
        logPerformanceEvent(
            name: "explicit_state_refresh_failure", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt),
            attributes: ["reason": Self.foregroundResumeStateReason])
    }

    func stop() {
        guard let stopContext = beginStop() else { return }
        trace("stop")
        Task {
            await detachForStop(
                using: stopContext.channel, clientID: stopContext.clientID, pendingAttachment: stopContext.pendingAttachment,
                pendingAutomaticTakeover: stopContext.pendingAutomaticTakeover, shouldDetach: stopContext.shouldDetach,
                timeout: Self.dismissalDetachTimeout)
        }
    }

    func prepareForBackNavigation() async {
        guard let stopContext = beginStop() else { return }
        // Logged here rather than in `beginStop()`: `stop()` also reaches `beginStop()` from `onDisappear`,
        // which covers forced teardowns (a device switch, a revoked pairing), and those are not the user
        // leaving the terminal. Only the back control's own path is a `terminal_back`.
        logPerformanceEvent(
            name: "terminal_back", elapsedMS: DevicePerformanceLog.elapsedMS(sinceUptimeNanoseconds: openBeginUptimeNanoseconds),
            attributes: DevicePerformanceLog.batteryAttributes())
        trace("back_detach_begin")
        await detachForStop(
            using: stopContext.channel, clientID: stopContext.clientID, pendingAttachment: stopContext.pendingAttachment,
            pendingAutomaticTakeover: stopContext.pendingAutomaticTakeover, shouldDetach: stopContext.shouldDetach,
            timeout: Self.dismissalDetachTimeout)
        trace("back_detach_end")
    }

    private func beginStop() -> (
        channel: SpacesDeviceAPICommandChannel, clientID: String, pendingAttachment: ViewerAttachmentOperation?,
        pendingAutomaticTakeover: Task<Void, Never>?, shouldDetach: Bool
    )? {
        guard !hasSentStopDetach else { return nil }
        batterySampleTimerTask?.cancel()
        batterySampleTimerTask = nil
        // A toggle whose shift never landed before the detail stopped is not a sample: a retained detail's
        // next lifecycle would otherwise close it out with the time away from the terminal included.
        pendingKeyboardToggle = nil
        runState = .stopped(detachSent: true)
        let pendingAttachment = viewerAttachmentOperation
        let pendingAutomaticTakeover = automaticTakeoverTask
        let shouldDetach = (hasAttachedToSession || pendingAttachment != nil || pendingAutomaticTakeover != nil) && !isEndedState
        let channel = pendingAttachment?.commandChannel ?? commandChannel
        let clientID = pendingAttachment?.clientID ?? remoteClient.id
        viewerAttachmentOperation = nil
        viewerAttachmentLifecycle &+= 1
        cancelAutomaticTakeover()
        takeoverAttemptState = .none
        hasAttachedToSession = false
        snapshotConfirmedAttachmentMode = nil
        attachmentIdentity = .unattached
        unjudgedAttachmentCandidate = nil
        ownerClientIDReportedByAttachAcknowledgement = nil
        pendingExpiredAttachmentReclaim = nil
        // The lifecycle bump above already makes a stale check's lifecycle comparison fail on its own,
        // but clearing it here keeps no armed check outliving the run it was armed for even in principle.
        reattachCheckAfterReconnect = nil
        hasAttemptedAutomaticTakeover = false
        sceneState = isSceneActive ? .active(resume: .none) : .backgrounded(resume: .none)
        // Paired with the arm in `prepareForBackgrounding()`: a retained detail that stops while the app is
        // away would otherwise hand its next open's resume a stamp from the run that ended, and that resume
        // would redial over the connect `start()` had just made, on the short budget a cold open needs.
        backgroundedAt = nil
        isForegroundRedialOwed = false
        hasConfirmedOwnerInputReadiness = false
        isInputSurfaceReady = false
        cancelAllConnectAttempts()
        endedStateTask?.cancel()
        endedStateTask = nil
        // A stop is the end of this run's lifecycle, not evidence about the connection: leaving the
        // banner and stage 2 ladder stale would show a retained detail's next start() picking up mid
        // outage, immediately displaying a banner and skipping straight to backoff, for a session that
        // never observed its own failure.
        clearConnectionOutage()
        releaseOpenScreenHold(reason: "stop")
        cancelTrailingRenderUpdateResync()
        isRenderUpdateResyncFetchInFlight = false
        bufferedInputFlushTask?.cancel()
        bufferedInputFlushTask = nil
        scrollCoalescer.cancel()
        discardLocalScrollback(reason: "stop")
        cancelQueuedInputSends()
        ownershipSynchronizationTask?.cancel()
        ownershipSynchronizationTask = nil
        bufferedInputText = ""
        viewportSize = nil
        lastSentResizeSize = nil
        resizeSerial = 0
        needsOwnershipSynchronizationAfterCurrentRun = false
        ownerRenderEpochState = nil
        // The retained screen belongs to an open, not to the model: the next `start()` paints it again
        // from the store, which is also what a retained detail's own reopen goes through.
        clearRetainedScreenPaint()
        invalidateLinkPreviewRequests()
        isPreparingLinkPreview = false
        linkPreviewErrorMessage = nil
        linkPreview = nil
        safariLink = nil
        linkNotice = nil
        ownerRecoveryGraceDeadline = nil
        reportedOwnerReadyEpochID = nil
        reportedOwnerNonblankEpochID = nil
        hasRetriedEndedStateAfterStreamClose = false
        ownershipSyncState = .idle
        return (channel, clientID, pendingAttachment, pendingAutomaticTakeover, shouldDetach)
    }

    private func detachForStop(
        using currentChannel: SpacesDeviceAPICommandChannel, clientID: String, pendingAttachment: ViewerAttachmentOperation?,
        pendingAutomaticTakeover: Task<Void, Never>?, shouldDetach: Bool, timeout: Duration
    ) async {
        if let pendingAttachment { _ = try? await pendingAttachment.task.value }
        if let pendingAutomaticTakeover { await pendingAutomaticTakeover.value }
        if shouldDetach {
            do {
                try await detachTerminal(clientID: clientID, timeout: timeout, commandChannel: currentChannel)
                trace("detach_success")
            } catch { trace("detach_failure error=\(sanitizedTraceDetail(error.localizedDescription))") }
        }
        await currentChannel.close()
    }

    private func detachTerminal(clientID: String, timeout: Duration, commandChannel: SpacesDeviceAPICommandChannel) async throws {
        try await bridgeClient.detach(sessionID: session.id, clientID: clientID, timeout: timeout, commandChannel: commandChannel)
    }

    private func loadEndedState() async {
        let lifecycle = viewerAttachmentLifecycle
        let clientID = remoteClient.id
        guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return }
        connectionState = .connecting
        defer {
            // Only the current lifecycle's own connect/reconnect settles `connectionState` back to
            // `.idle` here: on the stale-lifecycle path, another, current lifecycle's connect/reconnect
            // already owns whatever `connectionState` currently holds, and this defer must not stomp on
            // it.
            if isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) {
                connectionState = .idle
                endedStateTask = nil
            }
        }
        trace("ended_state_load")
        // A successful load applies the ended state through `applyReducedState`'s `isEndedState` block,
        // which clears the outage banner itself; nothing further is needed here.
        await refreshLatestState(
            timeout: Self.stateRequestTimeout, ignoreTransientTimeout: false, reason: "ended_initial", lifecycle: lifecycle, clientID: clientID)
    }

    private var renderModeValue: TerminalViewerRenderMode {
        if isEndedState { return .ended }
        if isOwner { return hasConfirmedOwnerInputReadiness && ownerRenderEpochState != nil ? .ownerLive : .ownerBootstrapping }
        return .status
    }

    func takeOver() async { await takeOver(automaticContext: nil) }

    private func takeOver(automaticContext: AutomaticTakeoverContext?) async {
        // Demo Mode is view-only; the backend rejects takeover, so never enter the input path.
        guard !isDemoMode else { return }
        guard !isEndedState else { return }
        guard !isBusy else { return }
        guard automaticContext.map(isCurrentAutomaticTakeover) ?? true else { return }
        let clientID = automaticContext?.clientID ?? remoteClient.id
        let lifecycle = automaticContext?.lifecycle ?? viewerAttachmentLifecycle
        guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return }
        hasAttemptedAutomaticTakeover = true
        didLastTakeoverFailTransiently = false
        hasConfirmedOwnerInputReadiness = false
        isInputSurfaceReady = false
        takeoverAttemptState = .awaitingConfirmation
        // Runs on every exit (normal return, early guard return, or throw), so this is the one place
        // that reliably resolves this attempt's final `isBusy` regardless of which branch below produced
        // it. `isBusy` is written as a literal here rather than read through the computed property:
        // this statement is what resolves it, so reading it back would see this attempt's own
        // still-unresolved `.awaitingConfirmation` case. `isAwaitingTakeoverConfirmation` keeps reading
        // the computed property — this defer never resolves that component itself, it is left exactly
        // as whichever branch below (or the early guards above, if none ran) already settled it.
        defer {
            let isStillCurrentAttempt =
                isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) && (automaticContext.map(isCurrentAutomaticTakeover) ?? true)
            takeoverAttemptState = TerminalViewerTakeoverAttemptState(
                isBusy: isStillCurrentAttempt ? false : isBusy, isAwaitingTakeoverConfirmation: isAwaitingTakeoverConfirmation)
        }
        trace("takeover_begin")
        do {
            let takeoverState = try await takeOverTerminal(clientID: clientID, timeout: Self.inputRequestTimeout)
            guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return }
            guard automaticContext.map(isCurrentAutomaticTakeover) ?? true else { return }
            // This await sits behind the reduction pipeline's strict FIFO: whatever the live subscription
            // already submitted ahead of this response reduces first, and only then does the takeover
            // response reduce and apply. That is accepted rather than worked around: reduction is off the
            // main actor and keeps up with a single subscription's flush rate, so the backlog it can be
            // behind is small and draining, and the alternative — jumping this response to the front of the
            // queue — would apply it against a reduction chain that has not yet seen everything submitted
            // before it, corrupting the delta baseline the chain depends on staying in submission order.
            // `isBusy` and `isAwaitingTakeoverConfirmation` are held across the wait by design, so the UI
            // stays in its "taking over" state for the whole ride rather than settling early on stale state.
            // In-band, unlike every other response this model reads state out of: this payload is the
            // acknowledgment of a mutation this client just made, and it carries the attachment snapshot
            // naming this device the owner — the state the lines below decide the takeover's outcome
            // from. The out-of-band ordering exists for a response that describes a session the stream has
            // moved past, which this one cannot be; applying that rule here would let a stream payload
            // that raced it refuse the snapshot on `emittedAt` alone and leave a successful takeover
            // reading as unconfirmed.
            //
            // Applying it in band costs no screen either: the daemon answers a takeover with the session's
            // metadata alone, so this payload carries no render update, touches no delta baseline, and
            // changes nothing but the attachment. The frame for the epoch the transfer opens comes down the
            // subscription instead, as the `attachment_state` broadcast every subscriber receives.
            if let takeoverState { await applyLatestState(takeoverState, isOutOfBand: false, isCommandResponse: true, lifecycle: lifecycle) }
            guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return }
            guard automaticContext.map(isCurrentAutomaticTakeover) ?? true else { return }
            if !isOwner {
                await refreshLatestState(
                    timeout: Self.inputRequestTimeout, ignoreTransientTimeout: true, reason: "takeover_confirmation", lifecycle: lifecycle,
                    clientID: clientID)
            }
            guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return }
            guard automaticContext.map(isCurrentAutomaticTakeover) ?? true else { return }
            errorMessage = nil
            if !isOwner {
                takeoverAttemptState = TerminalViewerTakeoverAttemptState(isBusy: isBusy, isAwaitingTakeoverConfirmation: false)
                trace("takeover_unconfirmed")
                return
            }
            takeoverAttemptState = TerminalViewerTakeoverAttemptState(isBusy: isBusy, isAwaitingTakeoverConfirmation: false)
            trace("takeover_success state=\(takeoverState == nil ? 0 : 1) owner=\(isOwner ? 1 : 0)")
        } catch {
            guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return }
            guard automaticContext.map(isCurrentAutomaticTakeover) ?? true else { return }
            // Resolved immediately (not left to the defer above): the exit below can call
            // `handleAuthenticationFailure`, which reads `isBusy` while deriving its own
            // `takeoverAttemptState`, and that read must see this attempt's confirmation already
            // cleared rather than its stale `.awaitingConfirmation` case.
            takeoverAttemptState = TerminalViewerTakeoverAttemptState(isBusy: isBusy, isAwaitingTakeoverConfirmation: false)
            if Self.isTransientReconnectError(error) {
                trace("takeover_transient_failure error=\(sanitizedTraceDetail(error.localizedDescription))")
                errorMessage = nil
                didLastTakeoverFailTransiently = true
                return
            }
            if handleAuthenticationFailure(error) { return }
            trace("takeover_failure error=\(sanitizedTraceDetail(error.localizedDescription))")
            errorMessage = error.localizedDescription
        }
    }

    private func takeOverTerminal(clientID: String, timeout: Duration) async throws -> GhosttyRemoteSessionStatePayload? {
        try await bridgeClient.takeOver(sessionID: session.id, clientID: clientID, timeout: timeout, commandChannel: commandChannel)
    }

    func updateViewportSize(columns: Int, rows: Int) {
        let resolved = (columns: max(columns, 1), rows: max(rows, 1))
        guard viewportSize?.columns != resolved.columns || viewportSize?.rows != resolved.rows else { return }
        if isDemoMode {
            // Demo Mode never takes ownership, so the owner resize handshake below never runs and the
            // in-memory backend would only ever serve its smallest (phone) recording. Report the viewport
            // to the backend and refresh so it serves the recording captured nearest this size. Applies
            // regardless of run state: the read-only recorded surface reports its viewport once mounted.
            viewportSize = resolved
            let lifecycle = viewerAttachmentLifecycle
            let clientID = remoteClient.id
            Task { [weak self] in
                await self?.applyDemoViewportResize(columns: resolved.columns, rows: resolved.rows, lifecycle: lifecycle, clientID: clientID)
            }
            return
        }
        guard !isEndedState else { return }
        viewportSize = resolved
        // The surface reports its grid after the first payloads have already been reduced, so a session
        // already running at this grid delivered the frame the hold waits for before there was anything to
        // match it against; `matchesLatestFrame` is how that frame still counts, and it ends the hold here
        // because no later frame would match it either and a quiet session sends no later frame at all.
        //
        // `latestStateLifecycle == viewerAttachmentLifecycle` gates this: a retained detail's model
        // survives `stop()`/`start()`, and for a non-owner viewer `beginStop` leaves `latestState` holding
        // the previous lifecycle's render snapshot so the view still has something to draw while stopped.
        // A frame stored by a previous lifecycle says nothing about what the restarted subscription will
        // deliver, so it must not release this lifecycle's hold just because its grid happens to match.
        if openScreenHold.isHolding,
            openScreenHold.setViewport(
                columns: resolved.columns, rows: resolved.rows,
                matchesLatestFrame: latestStateLifecycle == viewerAttachmentLifecycle ? latestState.map(matchesReportedViewport) ?? false : false)
        {
            cancelOpenScreenHoldTimers()
            trace("open_screen_hold_release reason=viewport_matches_stored_frame")
            logFirstPaint(holdReleasedBy: "stored_frame", columns: resolved.columns, rows: resolved.rows)
            paintFirstScreenAfterOpenScreenHoldRelease()
        }
        trace(
            "viewport_update columns=\(resolved.columns) rows=\(resolved.rows) owner=\(isOwner ? 1 : 0) busy=\(isBusy ? 1 : 0) syncing=\(isSynchronizingOwnership ? 1 : 0) sync_scheduled=\(isOwnershipSynchronizationScheduled ? 1 : 0)"
        )
        if isOwner && !isBusy {
            if isSynchronizingOwnership {
                needsOwnershipSynchronizationAfterCurrentRun = true
                trace("ownership_sync_reschedule_after_current")
            } else {
                scheduleOwnershipSynchronization()
            }
        }
    }

    /// Tells the demo backend the current viewport and refreshes so it swaps in the recording captured
    /// nearest this size. The demo backend ignores the epoch/serial and just records the requested grid,
    /// so the available (nil) owner state is fine to pass. A full-frame recording always replaces the
    /// prior frame in the state reducer, so the refreshed grid's frame renders without any revision
    /// bookkeeping.
    ///
    /// That last part is why this response alone is applied in-band: each recorded grid is an independent
    /// capture with its own revisions and owner epoch, not one session's chain, so a viewport that shrinks
    /// back to a smaller grid asks for a recording the out-of-band ordering would read as a delayed
    /// response and refuse — leaving the wide recording on a narrow screen. Nothing races this read
    /// either: the demo stream emits its recording once and never updates.
    private func applyDemoViewportResize(columns: Int, rows: Int, lifecycle: UInt64, clientID: String) async {
        guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return }
        do {
            try await bridgeClient.resize(
                context: TerminalCommandContext(sessionID: session.id, clientID: clientID, ownerEpoch: currentOwnerEpoch), columns: columns,
                rows: rows, resizeSerial: nil, timeout: Self.stateRequestTimeout)
        } catch {
            // A demo resize only records the viewport in memory; a failure leaves the current frame in
            // place, so there is nothing to recover.
            trace("demo_viewport_resize_failure error=\(sanitizedTraceDetail(error.localizedDescription))")
        }
        let refreshedState = await refreshLatestState(
            timeout: Self.stateRequestTimeout, ignoreTransientTimeout: true, applyToLatestState: false, reason: "demo_viewport_resize",
            lifecycle: lifecycle, clientID: clientID)
        guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return }
        if let refreshedState { await applyLatestState(refreshedState, isOutOfBand: false, lifecycle: lifecycle) }
    }

    func sendText(_ text: String, appendNewline: Bool = false, asPaste: Bool = false) async {
        guard isOwner else { return }
        guard acceptsInput, hasConfirmedOwnerInputReadiness else { return }
        guard !text.isEmpty else { return }
        flushPendingScroll()
        endLocalScrollGesture(reason: "input")
        // Typing ends the selection; a paste is not typing and the selection it replaces is the user's to keep.
        if !asPaste { clearClientSelection() }
        if appendNewline {
            flushBufferedInputText()
            enqueueInputSend(kind: "send_text", detail: "\(text)\\n") { [weak self, text] in
                guard let self else { return }
                try await self.performSendTextRequest(text, appendNewline: true, asPaste: asPaste)
            }
            return
        }
        if asPaste {
            flushBufferedInputText()
            enqueueInputSend(kind: "send_text", detail: text) { [weak self, text] in
                guard let self else { return }
                try await self.performSendTextRequest(text, asPaste: true)
            }
            return
        }
        bufferInputText(text)
    }

    func sendKey(_ key: String) async {
        guard isOwner else { return }
        guard acceptsInput, hasConfirmedOwnerInputReadiness else { return }
        flushPendingScroll()
        endLocalScrollGesture(reason: "input")
        clearClientSelection()
        // Cmd+K clears the session's screen and scrollback, and the daemon records that clear in the
        // transcript, so a fresh read reproduces it while the replay already built predates it and still
        // holds the rows the clear removed. Discarded here at the send rather than left to the
        // `.clearScreen` payload the daemon broadcasts back, so a gesture made during the round trip
        // cannot scroll the stale rows.
        if TerminalKeyInput.hostAction(for: key) == .clearScreenAndScrollback { discardLocalScrollback(reason: "clear_screen") }
        flushBufferedInputText()
        enqueueInputSend(kind: "send_key", detail: key) { [weak self, key] in
            guard let self else { return }
            try await self.performSendKeyRequest(key)
        }
    }

    func attachComposerImage(_ attachment: TerminalComposerAttachment) {
        guard !isSendingComposedMessage else { return }
        composerAttachments.append(attachment)
        composerErrorMessage = nil
    }

    /// Stages a clipboard image in the composer: a valid image becomes an attachment, a rejected one
    /// surfaces its reason. Returns whether the clipboard actually held an image, so a caller that pastes
    /// text otherwise (the composer's own paste, the terminal's paste routes) can fall through.
    func pasteClipboardImageIntoComposer(from pasteboard: UIPasteboard = .general) -> Bool {
        switch TerminalUIPasteboardImageReader.readImage(from: pasteboard) {
        case .image(let attachment):
            attachComposerImage(attachment)
            return true
        case .rejected(let message):
            composerErrorMessage = message
            return true
        case .noImage: return false
        }
    }

    func removeComposerAttachment(id: UUID) {
        guard !isSendingComposedMessage else { return }
        composerAttachments.removeAll { $0.id == id }
    }

    /// The composer can send when the session accepts owner input (same gating as typing) and the draft
    /// has content — either non-whitespace text or at least one attachment — and no send is in flight.
    var canSendComposedMessage: Bool {
        guard acceptsInput, hasConfirmedOwnerInputReadiness, !isSendingComposedMessage else { return false }
        let hasText = !composerDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasText || !composerAttachments.isEmpty
    }

    /// Sends the composed message as a single ordered burst: the typed text, then each image, then Enter.
    /// The whole sequence runs inside one serial-queue closure so it stays ordered relative to any other
    /// input and never interleaves. Enter is only sent after every prior step succeeds, so a partial
    /// failure leaves the draft intact and nothing is submitted.
    func sendComposedMessage() async {
        guard canSendComposedMessage, isOwner else { return }
        flushPendingScroll()
        endLocalScrollGesture(reason: "input")
        clearClientSelection()
        flushBufferedInputText()
        let draftText = composerDraftText
        // Capture only the Sendable payloads (not the attachments, whose UIImage thumbnails are not
        // Sendable) for the detached serial-queue closure.
        let attachments = composerAttachments
        let payloads = attachments.map(\.payload)
        let attachmentIDs = attachments.map(\.id)
        isSendingComposedMessage = true
        composerErrorMessage = nil
        enqueueComposedInputSend(text: draftText, payloads: payloads, attachmentIDs: attachmentIDs)
    }

    private func enqueueComposedInputSend(text: String, payloads: [TerminalImageAttachmentPayload], attachmentIDs: [UUID]) {
        let detail = "text_bytes=\(text.utf8.count) attachments=\(payloads.count)"
        logPerformanceEvent(
            name: "input_command_enqueue", count: detail.utf8.count, attributes: inputCommandAttributes(kind: "composer_send", detail: detail))
        // A dedicated enqueue (rather than the generic `enqueueInputSend`) because the composer owns its
        // own completion: a partial failure must surface via `composerErrorMessage` and preserve the draft
        // rather than the generic `errorMessage` path, and success must clear the draft — while still
        // sharing `inputSendQueue` so it stays ordered with any buffered text/keys.
        inputSendQueue.enqueue(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            if Task.isCancelled {
                await MainActor.run { self.finishCanceledComposedSend() }
                return
            }
            await MainActor.run { self.writeE2EEventIfNeeded(kind: "composer_send_begin", detail: detail) }
            let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            // Ordering rationale: text first, then image paths, then Enter. Trailing paths read as
            // arguments to the typed text, and the risky large upload happens after the cheap text
            // send. A separator space follows the text (when images follow) and separates images.
            if hasText {
                do { try await self.performSendTextRequest(text + (payloads.isEmpty ? "" : " "), asPaste: true) } catch {
                    await MainActor.run { self.finishComposedSend(with: error, failedStep: .text) }
                    return
                }
            }
            for (index, payload) in payloads.enumerated() {
                if index > 0 {
                    do { try await self.performSendTextRequest(" ", asPaste: true) } catch {
                        await MainActor.run { self.finishComposedSend(with: error, failedStep: .image) }
                        return
                    }
                }
                do { try await self.performPasteImageRequest(payload) } catch {
                    await MainActor.run { self.finishComposedSend(with: error, failedStep: .image) }
                    return
                }
            }
            do { try await self.performSendKeyRequest("enter") } catch {
                await MainActor.run { self.finishComposedSend(with: error, failedStep: .enter) }
                return
            }
            await MainActor.run { self.finishComposedSend(with: nil, sentDraftText: text, sentAttachmentIDs: attachmentIDs) }
        }
    }

    private func finishComposedSend(
        with error: Error?, failedStep: ComposedSendStep? = nil, sentDraftText: String? = nil, sentAttachmentIDs: [UUID] = []
    ) {
        isSendingComposedMessage = false
        guard let error else {
            writeE2EEventIfNeeded(kind: "composer_send_success", detail: nil)
            if composerDraftText == sentDraftText { composerDraftText = "" }
            let sentAttachmentIDs = Set(sentAttachmentIDs)
            composerAttachments.removeAll { sentAttachmentIDs.contains($0.id) }
            composerErrorMessage = nil
            if isOwner {
                hasConfirmedOwnerInputReadiness = true
                isInputSurfaceReady = true
            }
            return
        }
        writeE2EEventIfNeeded(kind: "composer_send_failure", detail: error.localizedDescription)
        // Same rule as `handleInputSendError`: a stopping viewer, or a cancellation from any other
        // teardown that cancels the send queue, failed this send itself. `cancelQueuedInputSends` has
        // already cleared `composerErrorMessage`, and the draft is kept either way.
        if isStopping || error is CancellationError { return }
        // Keep the entire draft (text + all attachments) so the user can retry without recomposing.
        if routeInputSendRecovery(error) {
            composerErrorMessage = nil
            return
        }
        switch failedStep {
        case .text: composerErrorMessage = "Couldn't send the message. Nothing was submitted."
        case .enter: composerErrorMessage = "The message was sent but couldn't be submitted. Retrying will send the whole message again."
        case .image, nil: composerErrorMessage = "Couldn't send an image. Nothing was submitted — the terminal line may contain partial text."
        }
    }

    private func finishCanceledComposedSend() {
        guard isSendingComposedMessage else { return }
        isSendingComposedMessage = false
        composerErrorMessage = nil
    }

    private func cancelQueuedInputSends() {
        inputSendQueue.cancelAll()
        finishCanceledComposedSend()
    }

    private func performPasteImageRequest(_ payload: TerminalImageAttachmentPayload) async throws {
        // Carries the current owner epoch when there is one and none when there is not, like every other
        // input this viewer sends: an absent epoch means the paste is not epoch-gated, not that the
        // terminal is unready.
        let context = TerminalCommandContext(sessionID: session.id, clientID: remoteClient.id, ownerEpoch: currentOwnerEpoch)
        try await performRequestUsingInputChannel { [bridgeClient, context, payload] commandChannel in
            try await bridgeClient.pasteImage(
                context: context, fileExtension: payload.fileExtension, imageData: payload.imageData, timeout: Self.pasteImageRequestTimeout,
                commandChannel: commandChannel)
        }
    }

    /// Pushes the app's effective light/dark appearance to the live session so the daemon re-themes it
    /// while the terminal is open. Called when the resolved appearance changes (a mode flip, or an OS trait
    /// change while the mode follows the system). Not owner-gated: appearance is a per-client view
    /// preference, and last-writer-wins across clients is the accepted semantic. Best-effort — a failed
    /// re-theme leaves the session on its prior appearance until the next attach or appearance change.
    func sendAppearance(_ appearance: ThemeAppearance) async {
        guard appearance != lastAppearanceSentToSession else { return }
        lastAppearanceSentToSession = appearance
        // The replay bakes the theme it was built with into every cell it paints, and a page already on
        // the wire captured the previous appearance before this switch. Both are dropped rather than
        // repainted: the session is re-themed from here, so the next read rebuilds the replay at the
        // appearance the session's own frames now carry instead of drawing the old palette over them.
        discardLocalScrollback(reason: "appearance_changed")
        trace("send_appearance value=\(appearance == .dark ? "dark" : "light")")
        do { try await bridgeClient.setAppearance(sessionID: session.id, clientID: remoteClient.id, appearance: appearance) } catch {
            trace("send_appearance_failure error=\(sanitizedTraceDetail(error.localizedDescription))")
        }
    }

    /// One scroll event of the gesture in motion. Synchronous, and deliberately so: on the local path the
    /// answer is a frame this client paints itself, so a hop per event would put a turn between the finger
    /// and the screen.
    func sendScroll(horizontal: Double, vertical: Double, scrollMods: Int32 = 0, pointerPosition: TerminalScrollPointerPosition? = nil) {
        switch latchedRoutingForScrollGesture() {
        case .localReplay:
            // The gesture these deltas belong to was ended by a keystroke or a jump to the bottom, both of
            // which moved the session to a screen the replay's viewport does not describe. Cleared by
            // `noteScrollGestureBegan`, so the next flick scrolls.
            guard !isScrollGestureCancelled else { return }
            applyLocalScroll(vertical: vertical, scrollMods: scrollMods)
        case .daemonWheel:
            guard isOwner, keepsTerminalInputSurfaceActive else { return }
            flushBufferedInputText()
            scrollCoalescer.append(horizontal: horizontal, vertical: vertical, scrollMods: scrollMods, pointerPosition: pointerPosition)
        }
    }

    func flushPendingScroll() { scrollCoalescer.flush() }

    /// Forwards a tap as one click at the cell under the finger, reporting whether it was sent. The host
    /// view has already established that the application on the other end is tracking the mouse and that
    /// no link claimed the tap; this adds the half of the gate that is client state.
    ///
    /// A local replay is this client's own screen of history held above the session's live frames, so the
    /// cell under the finger there is not a cell the application drew and the tap keeps its focus-only
    /// handling until the reader is back at the live bottom.
    ///
    /// Press and release ride the same serial input queue as keys and scroll batches, enqueued in that
    /// order, so the pair can neither reorder against each other nor interleave with a keystroke. Pending
    /// input is flushed ahead of them for the same reason: a click after typed text has to reach the
    /// application after that text.
    @discardableResult func sendMouseClick(button: UInt8, at pointerPosition: TerminalScrollPointerPosition) -> Bool {
        guard sendMouseButton(button: button, pressed: true, at: pointerPosition) else { return false }
        sendMouseButton(button: button, pressed: false, at: pointerPosition)
        return true
    }

    /// Forwards one press or release to a program tracking the mouse, under `sendMouseClick`'s gate. A
    /// long-press drag sends the press when the finger goes down and the release when it lifts, with
    /// `sendMouseMotion` between.
    @discardableResult func sendMouseButton(button: UInt8, pressed: Bool, at pointerPosition: TerminalScrollPointerPosition) -> Bool {
        guard canForwardMouse else { return false }
        flushPendingScroll()
        flushBufferedInputText()
        enqueueInputSend(kind: "mouse_button", detail: pressed ? "press" : "release") { [weak self, button, pressed, pointerPosition] in
            guard let self else { return }
            try await self.performMouseButtonRequest(button: button, pressed: pressed, pointerPosition: pointerPosition)
        }
        return true
    }

    /// Forwards pointer motion over a new cell to a program tracking the mouse. The host view has
    /// already applied the frame's `mouseTrackingLevel`. Motion rides the queue as supersedable: a burst
    /// the wire cannot keep up with collapses to the newest position, while presses and releases are
    /// never dropped or reordered.
    @discardableResult func sendMouseMotion(at pointerPosition: TerminalScrollPointerPosition) -> Bool {
        guard canForwardMouse else { return false }
        enqueueInputSend(kind: "mouse_motion", detail: "motion", supersedable: true) { [weak self, pointerPosition] in
            guard let self else { return }
            try await self.performMouseMotionRequest(pointerPosition: pointerPosition)
        }
        return true
    }

    /// Whether a mouse event may go to the program: this client owns input, and the cell under the finger
    /// is one the program drew rather than a cell of this client's own replay.
    private var canForwardMouse: Bool { isOwner && acceptsInput && hasConfirmedOwnerInputReadiness && !isShowingLocalScrollFrame }

    /// Returns the screen to the session's newest frame, for the jump-to-bottom control offered while
    /// `isScrolledIntoScrollback` is true.
    ///
    /// A local replay is this client's own screen drawn over frames that never stopped arriving, so
    /// dropping it shows the session's current screen with no request at all. Only a gesture that moved
    /// the session's own viewport owes the daemon anything, and there the coalescer is flushed first: an
    /// in-flight scroll batch (a fast swipe still draining) would otherwise land after the jump and drag
    /// the viewport back into scrollback, undoing it.
    func scrollToBottom() async {
        if isShowingLocalScrollFrame {
            endLocalScrollGesture(reason: "jump_to_bottom")
            return
        }
        guard isOwner else { return }
        guard keepsTerminalInputSurfaceActive else { return }
        flushPendingScroll()
        enqueueInputSend(kind: "scroll_to_bottom", detail: "bottom") { [weak self] in
            guard let self else { return }
            try await self.performScrollToBottomRequest()
        }
    }

    // MARK: - Client-local scrollback

    private enum LocalScrollbackState {
        case idle
        case loading(LocalScrollbackLoad)
        case ready(TerminalLocalScrollbackModel)
        case unavailable
    }

    /// The grid a replay is armed at. A tuple would do, but a named type is what lets the armed grid be
    /// compared and stored without repeating the pair everywhere.
    private struct TerminalLocalScrollbackGrid: Equatable {
        let columns: Int
        let rows: Int
    }

    /// What a transcript load in flight owes the replay it installs: the rows the gesture scrolled while
    /// the page was on the wire, and the replay an incremental page appends to.
    ///
    /// While a load holds a `model`, that model belongs to the load: the main actor neither scrolls nor
    /// appends it, because the append itself runs off the main actor (see `finishLoadingLocalScrollback`).
    private struct LocalScrollbackLoad {
        var pendingDeltaRows: Int
        var model: TerminalLocalScrollbackModel?
    }

    /// One transcript read for the replay. A continuation read (`fromByteOffset` set) appends to the
    /// replay that asked for it; a suffix read builds a new one, and `restoreRowsFromBottom` is where its
    /// viewport is put afterwards so the rows on screen do not move across a deeper page.
    private struct LocalScrollbackFetch {
        let maxBytes: Int
        let fromByteOffset: Int?
        let fileIdentity: UInt64?
        let restoreRowsFromBottom: Int

        /// A fresh page of history, replayed into a new model.
        static func suffix(maxBytes: Int, restoreRowsFromBottom: Int = 0) -> LocalScrollbackFetch {
            LocalScrollbackFetch(maxBytes: maxBytes, fromByteOffset: nil, fileIdentity: nil, restoreRowsFromBottom: restoreRowsFromBottom)
        }

        /// The bytes the session produced after the ones `model` already holds, bounded by the same page
        /// size a first read uses: the daemon answers a gap wider than that with a fresh suffix instead, so
        /// an idle replay on a chatty session never costs an unbounded read. The file identity is what
        /// proves the offset still names the bytes this replay ends with.
        static func continuation(after model: TerminalLocalScrollbackModel) -> LocalScrollbackFetch {
            LocalScrollbackFetch(
                maxBytes: TerminalScrollbackBudget.initialLocalScrollbackPageBytes, fromByteOffset: Int(model.transcriptEndByteOffset),
                fileIdentity: model.transcriptFileIdentity, restoreRowsFromBottom: 0)
        }

        /// The same read, carrying the viewport the replay is at when its bytes land. A continuation is
        /// started against a replay the user keeps scrolling, so where its rebuild belongs is known only
        /// then.
        func restoring(rowsFromBottom: Int) -> LocalScrollbackFetch {
            LocalScrollbackFetch(
                maxBytes: maxBytes, fromByteOffset: fromByteOffset, fileIdentity: fileIdentity, restoreRowsFromBottom: rowsFromBottom)
        }
    }

    /// Which path one scroll gesture's deltas take, from its first delta to the finger lifting.
    private enum ScrollGestureRouting {
        /// This client scrolls its own replay of the session's transcript and tells the daemon nothing.
        case localReplay
        /// The delta goes to the daemon as a wheel event, which is where it belongs while the session has
        /// something of its own to do with it: an application tracking the mouse, or an alternate screen,
        /// which has no scrollback for a replay to stand in for.
        case daemonWheel
    }

    /// The routing the gesture in motion is latched to, deciding it here if nothing has yet.
    ///
    /// Latched rather than re-read per delta because an application in the session enters and leaves the
    /// alternate screen, and enables and disables mouse tracking, whenever it likes, and a frame carrying
    /// that switch can land mid-flick. Re-deciding would split one gesture across both paths: the replay
    /// would stay on screen while the rest of the deltas went to the application, and the application
    /// would receive the tail of a flick whose start it never saw.
    private func latchedRoutingForScrollGesture() -> ScrollGestureRouting {
        if let latchedScrollGestureRouting { return latchedScrollGestureRouting }
        let routing = resolvedScrollGestureRouting()
        latchedScrollGestureRouting = routing
        return routing
    }

    /// Where a gesture starting right now belongs. A replay can only be built at the grid a frame carries,
    /// so a client with no frame has nothing local to scroll and the session's own viewport is all there
    /// is. With one, the daemon gets the gesture while the session has something of its own to do with it:
    /// the alternate screen (no scrollback of its own, so the swipe belongs to the full-screen application
    /// drawing it) or an application tracking the mouse (the wheel is its input). Everything else scrolls
    /// the replay; the daemon path keeps its own owner gate.
    ///
    /// Only two kinds of client ever get here. A non-owner mounts no terminal surface at all (it draws the
    /// status shell, with hit testing off), so no touch of its own reaches a scroll gesture: this routing
    /// runs for the interactive owner, or for an ended session's final frame.
    private func resolvedScrollGestureRouting() -> ScrollGestureRouting {
        guard let snapshot = latestState?.renderSnapshot else { return .daemonWheel }
        // An ended session has no application left to hand a wheel event to, whatever its final frame was
        // drawing, so its frozen screen scrolls the replay like any other history.
        guard !isEndedState else { return .localReplay }
        return snapshot.alternateScreenActive || snapshot.mouseReportingActive ? .daemonWheel : .localReplay
    }

    /// A scroll gesture began. This is what re-arms scrolling after a keystroke or a jump to the bottom
    /// ended the previous gesture: a fresh gesture is the user asking for history again, and only a fresh
    /// gesture can be, since the deltas that keep arriving from a cancelled one belong to the flick that
    /// was already ended.
    ///
    /// It is also where the gesture's routing is latched, from the frame on screen at this moment, and
    /// where the replay takes in whatever the session printed since it was last read. Taking that in here
    /// rather than per delta is what bounds a gesture to one read: a session printing throughout a flick
    /// would otherwise page on every frame, and the rows under the finger would be re-anchored mid-move.
    func noteScrollGestureBegan() {
        isScrollGestureCancelled = false
        latchedScrollGestureRouting = nil
        guard latestState?.renderSnapshot != nil else { return }
        guard latchedRoutingForScrollGesture() == .localReplay else {
            // A rerouted gesture must not drive a hidden screen: drop the stale replay so the daemon-bound
            // gesture below acts on the application the user can actually see.
            if isShowingLocalScrollFrame { leaveLocalScrollMode(reason: "rerouted") }
            return
        }
        guard case .ready(let model) = localScrollbackState, hasLiveFrameSinceLocalScrollbackRead else { return }
        loadLocalScrollbackContinuation(after: model)
    }

    /// A frame landed on this client's screen. Everything a replay is armed against is checked here, and
    /// this is also what arms the first one: the replay is prefetched off the session's first painted
    /// frame so the first flick is answered from memory rather than from a round trip.
    ///
    /// - Parameter carriesNewOutput: Whether the payload that produced `snapshot` proves the session
    ///   printed since the last one that did (`outputCarriesNewLocalScrollbackOutput`). A title,
    ///   attachment, heartbeat, or other metadata-only payload still lands here with `snapshot` reading
    ///   the previous frame carried forward by the merge, so the run-key and grid checks below run for
    ///   every payload, but only a payload proving new output may mark the jump control or ask the next
    ///   gesture to page one in.
    private func notePaintedFrameForLocalScrollback(_ snapshot: GhosttyTerminalSnapshot, carriesNewOutput: Bool) {
        // A relaunch truncates `output.log`, so a replay armed against the previous run holds bytes that
        // no longer exist. Judged on the run key rather than the whole run identity: the identity also
        // carries the run's exit timestamp, and a process exiting leaves every byte the replay holds
        // exactly where it was, so an ended pane keeps the history it is scrolled into.
        if let armedRunKey = localScrollbackRunKey, TerminalSessionRuntimeState.runKey(for: latestState?.runtimeState?.runIdentity) != armedRunKey {
            discardLocalScrollback(reason: "run_changed")
        }
        let grid = TerminalLocalScrollbackGrid(columns: snapshot.columns, rows: snapshot.rows)
        // A replay wraps its rows at the grid it was replayed into, so a rotation, the keyboard, or a split
        // view leaves it describing a screen the session no longer has. It is dropped rather than
        // reconciled, and the prefetch below rebuilds it at the grid the session now carries.
        if let armedGrid = localScrollbackGrid, armedGrid != grid { discardLocalScrollback(reason: "grid_changed") }
        if carriesNewOutput {
            hasLiveFrameSinceLocalScrollbackRead = true
            // A load a gesture has already claimed (nonzero pendingDeltaRows) is committed to painting the
            // replay once it installs, even though `isShowingLocalScrollFrame` is still false during the
            // load, so this frame must still mark the jump control for when that replay lands.
            if case .loading(let load) = localScrollbackState, load.pendingDeltaRows != 0 {
                hasLiveFrameDuringLocalScroll = true
            } else if isShowingLocalScrollFrame {
                hasLiveFrameDuringLocalScroll = true
            }
        }
        guard case .idle = localScrollbackState, !hasAttemptedLocalScrollbackRead else { return }
        guard grid.columns > 0, grid.rows > 0 else { return }
        beginLoadingLocalScrollback(
            .suffix(maxBytes: TerminalScrollbackBudget.initialLocalScrollbackPageBytes), load: LocalScrollbackLoad(pendingDeltaRows: 0, model: nil),
            isGestureInitiated: false)
    }

    /// Whether `output` proves the session printed since the last apply that did, for gating
    /// `hasLiveFrameSinceLocalScrollbackRead` and `hasLiveFrameDuringLocalScroll`. Both flags exist to
    /// answer "is there output below the replay the user hasn't seen", so an apply that carries no new
    /// output must not set them even though it still lands on `latestState.renderSnapshot` (a title,
    /// attachment, or heartbeat payload merges onto the previous frame rather than clearing it).
    ///
    /// `reportedOutputEndByteOffset` is preferred whenever the apply carries one. A payload's own render
    /// update is not by itself proof of new output: a resize, an appearance-driven repaint, or another
    /// viewer's selection changing all export a fresh full frame with nothing new in the transcript, and
    /// counting any of those would light the jump control's dot and page in a continuation read for bytes
    /// that were never appended. Only `.output` reason payloads carry the offset (see the reasons table in
    /// `TerminalRemoteSessionStateReason`), so an apply with none falls back to reason: `.output` still
    /// counts (belt-and-suspenders for an `.output` payload that somehow reaches here without an offset),
    /// every other reason does not, screen content and all.
    ///
    /// Both questions are asked of the reduction output rather than of the surviving payload, so that an
    /// `.output` payload the apply mailbox folded into a later full frame still counts: the survivor of
    /// such a fold stamps no offset and carries another reason, and reading it alone would leave a replay
    /// built before that output never paging in the bytes it is missing (see
    /// `TerminalRemoteStateReductionOutput.reportedOutputEndByteOffset`).
    private func outputCarriesNewLocalScrollbackOutput(_ output: TerminalRemoteStateReductionOutput) -> Bool {
        guard let outputEndByteOffset = output.reportedOutputEndByteOffset else { return output.reportsTranscriptOutput }
        guard outputEndByteOffset != lastObservedOutputEndByteOffset else { return false }
        lastObservedOutputEndByteOffset = outputEndByteOffset
        return true
    }

    private func applyLocalScroll(vertical: Double, scrollMods: Int32) {
        scrollLocalReplay(deltaRows: localScrollDeltaNormalizer.terminalViewportDeltaRows(vertical: vertical, scrollMods: scrollMods))
    }

    /// Scrolls the replay by `deltaRows` (negative toward older rows), reading the first page when this
    /// client has none yet. The route a pan takes, and the one a selection drag held past an edge takes.
    private func scrollLocalReplay(deltaRows: Int) {
        switch localScrollbackState {
        // A replay that could not be built at all cannot be built by trying again on the next event; the
        // gesture is absorbed rather than sent to the daemon, so the session's viewport is never moved by a
        // client that cannot show the result.
        case .unavailable: return
        // A sub-cell nudge normalizes to zero rows: nothing to scroll, and not worth paying for a page.
        case .loading(var load):
            guard deltaRows != 0 else { return }
            load.pendingDeltaRows += deltaRows
            localScrollbackState = .loading(load)
        case .ready(let model):
            guard deltaRows != 0 else { return }
            applyLocalScrollRows(deltaRows, model: model)
        case .idle:
            guard deltaRows != 0 else { return }
            beginLoadingLocalScrollback(
                .suffix(maxBytes: TerminalScrollbackBudget.initialLocalScrollbackPageBytes),
                load: LocalScrollbackLoad(pendingDeltaRows: deltaRows, model: nil), isGestureInitiated: true)
        }
    }

    /// Applies a gesture's rows to the replay, and reads deeper history when they run past what it holds.
    private func applyLocalScrollRows(_ deltaRows: Int, model: TerminalLocalScrollbackModel) {
        let scrolled = model.scroll(deltaRows: deltaRows)
        showLocalScrollPosition(model, snapshot: scrolled.snapshot)
        // The delta reached the replay's oldest row with rows left over while the daemon still holds
        // history above it: read the daemon's whole transcript budget once and restore the viewport to the
        // same distance from the bottom, so the rows on screen stay put, and carry the rows the replay
        // could not take so the gesture continues into the newly available history. The trigger is what
        // the replay consumed, not where it started: a last pan or momentum event can cross the boundary in
        // a single step and the gesture then ends with no further event to page on, so testing "was already
        // at the top" would drop that movement on the floor.
        guard scrolled.unappliedRows < 0, model.isAtTop, model.hasDeeperHistory else { return }
        beginLoadingLocalScrollback(
            .suffix(maxBytes: TerminalScrollbackBudget.defaultMaxBytes, restoreRowsFromBottom: model.rowsFromBottom),
            load: LocalScrollbackLoad(pendingDeltaRows: scrolled.unappliedRows, model: nil), isGestureInitiated: true)
    }

    /// Publishes where the replay now sits, or hands the screen back to the session's own frames when the
    /// replay sits on its newest row. At the bottom the live frame *is* the current screen, while the
    /// replay's newest row is only as fresh as the page it was read from: publishing the replay there
    /// would hide everything the session has written since and leave the jump-to-bottom control offering a
    /// return the reader has already made by hand.
    ///
    /// The gesture that got here keeps running rather than being cancelled. Its remaining downward deltas
    /// find the replay already at the bottom and move nothing, and an upward one re-enters the replay the
    /// handback rewound, with no read to pay for.
    private func showLocalScrollPosition(_ model: TerminalLocalScrollbackModel, snapshot: GhosttyTerminalSnapshot?) {
        guard model.rowsFromBottom > 0 else {
            leaveLocalScrollMode(reason: "scrolled_to_bottom")
            return
        }
        guard let snapshot else { return }
        publishLocalScrollSnapshot(snapshot, offsetRows: model.scrollbar.offset)
    }

    private func publishLocalScrollSnapshot(_ snapshot: GhosttyTerminalSnapshot, offsetRows: Int) {
        localScrollRevision &+= 1
        localScrollRender = GhosttyRemoteTerminalOwnerEpoch(
            sessionID: session.id, id: "local-scroll|\(localScrollRevision)", ownerEpoch: currentOwnerEpoch ?? 0, bootstrapSnapshot: snapshot)
        logPerformanceEvent(name: "scroll_local_frame", attributes: ["offset_rows": String(offsetRows)])
    }

    /// Hands the screen back to the session's own frames. The replay itself survives, rewound to its
    /// newest row: its bytes are still this session's history, and the next gesture continues from them.
    ///
    /// The rewind is what makes that next gesture start where the user is looking. The screen goes back to
    /// the session's own bottom here, so a replay left parked at the offset this gesture ended in would
    /// answer the next gesture's first delta out of the region the user already left, jumping them back
    /// into it.
    private func leaveLocalScrollMode(reason: String) {
        // Cleared ahead of the guard below: a gesture-claimed load can set this while still `.loading`
        // (see `notePaintedFrameForLocalScrollback`) and then fail or get cancelled before ever installing
        // a replay, leaving `localScrollRender` nil here, and the flag must not survive into whatever this
        // viewer shows next.
        hasLiveFrameDuringLocalScroll = false
        guard localScrollRender != nil else { return }
        localScrollRender = nil
        switch localScrollbackState {
        case .ready(let model): model.scrollToRowsFromBottom(0)
        // An install in flight owns where the replay is parked (it holds the replay off the main actor for
        // an append, and puts the viewport back itself for a rebuild), so the rewind is recorded here and
        // applied by that install instead.
        case .loading: isLocalScrollbackRewindPending = true
        case .idle, .unavailable: break
        }
        trace("local_scroll_exit reason=\(reason)")
    }

    /// Ends the gesture that was driving the replay and returns the screen to the session's own frames.
    /// Dropping the screen is not enough on its own: a flick interrupted mid-momentum keeps
    /// delivering deltas, and the first one after would republish the replay over the screen the session
    /// has moved on to.
    /// The autoscroll rows still waiting on a continuation read are dropped with it, or that read's
    /// failure would flush them over the screen the user just returned to.
    /// The autoscroll rows still waiting on a continuation read go with the gesture, or that read's
    /// failure would flush them over the screen the user just returned to.
    private func endLocalScrollGesture(reason: String) {
        pendingAutoscrollRows = 0
        isScrollGestureCancelled = true
        leaveLocalScrollMode(reason: reason)
    }

    /// Drops the replay and the local screen. The next painted frame, or the next gesture, builds a fresh
    /// one from a fresh read.
    private func discardLocalScrollback(reason: String) {
        leaveLocalScrollMode(reason: reason)
        // Cancelled unconditionally, ahead of the idle short-circuit below: a load can still be on the wire
        // even after its own failure path has already put the state back to `.idle` (the task keeps running
        // past that point only to reach its own `return`), so there is no state to read here that reliably
        // says whether a task is still outstanding.
        localScrollbackLoadTask?.cancel()
        localScrollbackLoadTask = nil
        // Cancelled with it, and for the same reason: a continuation runs against a replay this discard is
        // dropping, so its bytes have nothing left to append to.
        localScrollbackContinuationTask?.cancel()
        localScrollbackContinuationTask = nil
        // The replay a copy or select-all was waiting on is gone; the press is not replayed against a
        // different one.
        pendingSelectionReplay = nil
        pendingAutoscrollRows = 0
        guard !isIdleLocalScrollback || hasAttemptedLocalScrollbackRead else { return }
        localScrollbackGeneration &+= 1
        localScrollbackState = .idle
        localScrollbackRunKey = nil
        localScrollbackGrid = nil
        hasLiveFrameSinceLocalScrollbackRead = false
        hasAttemptedLocalScrollbackRead = false
        isLocalScrollbackRewindPending = false
        trace("local_scroll_discard reason=\(reason)")
    }

    private var isIdleLocalScrollback: Bool {
        if case .idle = localScrollbackState { return true }
        return false
    }

    /// Whether a replay is built and ready to scroll. Tests assert on it to tell a page that installed
    /// from one that was discarded or could not be replayed; nothing in the app reads it.
    var hasReadyLocalScrollbackForTesting: Bool {
        if case .ready = localScrollbackState { return true }
        return false
    }

    /// How far into the session's transcript the built replay reaches, which is what a continuation
    /// advances. Tests assert on it to tell a continuation that has installed from one still on the wire;
    /// nothing in the app reads it.
    var localScrollbackTranscriptEndForTesting: UInt64? {
        guard case .ready(let model) = localScrollbackState else { return nil }
        return model.transcriptEndByteOffset
    }

    /// Waits for the local scrollback read in flight, if any, to finish applying its result. A test that
    /// counts recorded transcript requests only learns a read went out; this is what says the model has
    /// taken in the answer, so the next gesture sees the state that answer left.
    func awaitLocalScrollbackLoadForTesting() async { await localScrollbackLoadTask?.value }

    /// - Parameter isGestureInitiated: Whether a scroll gesture in motion asked for this page, as opposed
    ///   to the prefetch a painted frame starts. It decides what a failed read does to that gesture; see
    ///   the failure path below.
    private func beginLoadingLocalScrollback(_ fetch: LocalScrollbackFetch, load: LocalScrollbackLoad, isGestureInitiated: Bool) {
        guard let snapshot = latestState?.renderSnapshot, snapshot.columns > 0, snapshot.rows > 0 else {
            // No frame to build a replay against (the stream dropped this client's screen). There is
            // nothing to load and nothing local worth holding the screen for.
            localScrollbackState = .idle
            leaveLocalScrollMode(reason: "no_frame")
            return
        }
        let grid = TerminalLocalScrollbackGrid(columns: snapshot.columns, rows: snapshot.rows)
        localScrollbackState = .loading(load)
        localScrollbackGrid = grid
        localScrollbackRunKey = TerminalSessionRuntimeState.runKey(for: latestState?.runtimeState?.runIdentity)
        hasAttemptedLocalScrollbackRead = true
        // Cleared as the read goes out, because the read answers with everything the transcript holds at
        // the daemon. From here the flag means "the session printed after that read was answered", which is
        // what the next gesture pages in.
        hasLiveFrameSinceLocalScrollbackRead = false
        // One load can install at a time: starting this one invalidates whatever an earlier one still owes,
        // so a response that outlived the state it was read for can never reach `finishLoading`. Cancelling
        // the superseded task (rather than leaving it to notice the generation mismatch on its own) is what
        // unblocks its network read now instead of at the transcript timeout. A continuation in flight is
        // superseded by this load too: it appends to a replay this load replaces.
        localScrollbackLoadTask?.cancel()
        localScrollbackContinuationTask?.cancel()
        localScrollbackContinuationTask = nil
        localScrollbackGeneration &+= 1
        let generation = localScrollbackGeneration
        let appearance = AppAppearanceStorage.current.resolvedThemeAppearance
        let theme = ActiveTheme.descriptor.terminal(for: appearance)
        let sessionID = session.id
        // Captured by value rather than read as `self.bridgeClient` inside the task: `SpacesDeviceAPIClient`
        // is a `Sendable` struct, so this costs nothing, and it is what lets the network read below run with
        // no strong reference to the model. `self` is captured weakly and not resolved until after that read
        // returns, so a discard that drops the last other strong reference (`stop()`, a viewer going off
        // screen) can deallocate the model while the read is still on the wire.
        let bridgeClient = self.bridgeClient
        let startedAt = Date()
        let stampsAtReadStart = liveFrameStamps.stamps
        localScrollbackLoadTask = Task { @MainActor [weak self] in
            let transcript: SpacesDeviceTerminalTranscriptResult
            do {
                transcript = try await bridgeClient.terminalTranscript(
                    sessionID: sessionID, maxBytes: fetch.maxBytes, fromByteOffset: fetch.fromByteOffset, fileIdentity: fetch.fileIdentity)
            } catch {
                // `SpacesDeviceAPIConnectionSupport.withTimeout` races the transport read against this
                // task's own cancellation (`withTaskCancellationHandler`), so a cancelled load unblocks here
                // promptly with a `CancellationError` rather than waiting out the transcript timeout;
                // `Task.isCancelled` is checked explicitly rather than trusting the error's type because a
                // generation bump with no cancellation reaching the transport (a race between the two) must
                // bail the same way. Either way the discard that caused it already moved the state and the
                // generation forward, so there is nothing left to unwind.
                guard !Task.isCancelled, let self, generation == self.localScrollbackGeneration, case .loading = self.localScrollbackState else {
                    return
                }
                self.localScrollbackState = .idle
                // Nothing further is owed for this gesture, so a screen drawn from the replay would sit
                // there frozen. Hand it back to the session's own frames instead. The read is not retried on
                // the next frame (`hasAttemptedLocalScrollbackRead` stays set); the next gesture retries it.
                //
                // A gesture-initiated read takes its gesture down with it: a read that fails fast (refused
                // connection, rejected token, a daemon erroring out) leaves a pan or its momentum still
                // delivering deltas, and every nonzero one would start another read that fails the same
                // way, so one flick would pay for a burst of them. Cancelling absorbs the rest of the
                // gesture; `noteScrollGestureBegan` starts the next one, which retries. A prefetch has no
                // gesture to cancel and stays retryable as it is.
                if isGestureInitiated {
                    self.endLocalScrollGesture(reason: "fetch_failed")
                } else {
                    self.leaveLocalScrollMode(reason: "fetch_failed")
                }
                self.trace("local_scroll_fetch_failure error=\(self.sanitizedTraceDetail(error.localizedDescription))")
                return
            }
            // `self` is resolved here, after the network read, and held for the remainder of this task: the
            // work left (a fast detached rebuild, then the install) is milliseconds, not the minutes a deep
            // transcript read can take, so retaining the model for it is not the leak this weak capture
            // exists to avoid.
            guard !Task.isCancelled, let self, generation == self.localScrollbackGeneration, case .loading(let load) = self.localScrollbackState
            else { return }
            self.logPerformanceEvent(
                name: "scrollback_page_fetch", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt), count: transcript.byteCount,
                attributes: ["incremental": fetch.fromByteOffset == nil ? "0" : "1"])
            guard self.transcriptBelongsToArmedRun(transcript) else {
                self.discardLocalScrollback(reason: "run_changed_during_fetch")
                return
            }
            await self.finishLoadingLocalScrollback(
                fetch, transcript: transcript, load: load, grid: grid, theme: theme, appearance: appearance, isGestureInitiated: isGestureInitiated,
                stampsAtReadStart: stampsAtReadStart)
        }
    }

    /// Reads the bytes the session printed since the replay last took any in, without taking the replay
    /// out of `.ready`: the gesture that asked for the read keeps scrolling the rows the replay already
    /// holds while the page is on the wire. Holding the replay for the whole read is what would freeze
    /// the first flick after any output for a round trip, which on a remote or congested link is the
    /// difference between a scroll and a stall.
    ///
    /// Only the install itself takes the replay over, because appending to it (or rebuilding it from a
    /// served suffix) runs off the main actor and the replay belongs to that hop exclusively while it
    /// does. That window is a local libghostty-vt replay of one page, not a network read, and the
    /// viewport comes back where the gesture left it.
    private func loadLocalScrollbackContinuation(after model: TerminalLocalScrollbackModel) {
        guard localScrollbackContinuationTask == nil else { return }
        let fetch = LocalScrollbackFetch.continuation(after: model)
        let grid = TerminalLocalScrollbackGrid(columns: model.columns, rows: model.rows)
        // Cleared as the read goes out, for the reason the first read clears it: from here the flag means
        // "the session printed after this read was answered", which is what the next gesture pages in.
        hasLiveFrameSinceLocalScrollbackRead = false
        // Pinned to the current generation, like every other read: a discard (input, a grid change, an
        // appearance change, a relaunch) bumps it, and nothing this read returns may install afterwards.
        let generation = localScrollbackGeneration
        let appearance = AppAppearanceStorage.current.resolvedThemeAppearance
        let theme = ActiveTheme.descriptor.terminal(for: appearance)
        let sessionID = session.id
        let bridgeClient = self.bridgeClient
        let startedAt = Date()
        let stampsAtReadStart = liveFrameStamps.stamps
        localScrollbackContinuationTask = Task { @MainActor [weak self] in
            let transcript: SpacesDeviceTerminalTranscriptResult
            do {
                transcript = try await bridgeClient.terminalTranscript(
                    sessionID: sessionID, maxBytes: fetch.maxBytes, fromByteOffset: fetch.fromByteOffset, fileIdentity: fetch.fileIdentity)
            } catch {
                guard !Task.isCancelled, let self, generation == self.localScrollbackGeneration else { return }
                self.localScrollbackContinuationTask = nil
                // Transient (a timeout, a daemon restarting, a device off the network): the replay keeps the
                // bytes it has and stays scrollable. The flag this read cleared goes back, because the
                // replay is still behind the session, and the next gesture asks again.
                self.hasLiveFrameSinceLocalScrollbackRead = true
                self.trace("local_scroll_continuation_failure error=\(self.sanitizedTraceDetail(error.localizedDescription))")
                self.flushPendingAutoscrollRows()
                // The state did not move, so a waiting copy or select-all is told here that its read ended.
                self.scheduleSelectionRequestAdvance()
                return
            }
            // The replay must still be the one this read was started for: a deeper page, or any discard,
            // replaces it, and those bytes belong to the replay that asked for them and to no other.
            guard !Task.isCancelled, let self, generation == self.localScrollbackGeneration, case .ready(let current) = self.localScrollbackState,
                current === model
            else { return }
            self.localScrollbackContinuationTask = nil
            self.logPerformanceEvent(
                name: "scrollback_page_fetch", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt), count: transcript.byteCount,
                attributes: ["incremental": "1"])
            guard self.transcriptBelongsToArmedRun(transcript) else {
                self.discardLocalScrollback(reason: "run_changed_during_fetch")
                return
            }
            // Where the gesture left the viewport, read now rather than when the request went out: a
            // rebuild puts the rows the user is looking at back the same distance above the newest row,
            // and an append leaves them where Ghostty pins them.
            let install = fetch.restoring(rowsFromBottom: model.rowsFromBottom)
            let load = LocalScrollbackLoad(pendingDeltaRows: self.takePendingAutoscrollRows(), model: model)
            self.localScrollbackState = .loading(load)
            // Gesture-initiated: the only caller is `noteScrollGestureBegan`, so a gesture is in motion
            // for the whole of this read and owns whatever it comes back with.
            await self.finishLoadingLocalScrollback(
                install, transcript: transcript, load: load, grid: grid, theme: theme, appearance: appearance, isGestureInitiated: true,
                stampsAtReadStart: stampsAtReadStart)
        }
    }

    /// Whether a read's bytes belong to the run the replay is armed against. The response says which run
    /// the daemon read them from: a relaunch that lands after a read started but before this viewer sees
    /// a state payload for it leaves the armed run unchanged, yet truncates `output.log`, so the bytes
    /// can belong to the new run. Both sides are keyed on the child process alone, so the run merely
    /// exiting mid-read is not mistaken for a relaunch. A read the daemon could not attribute to a run
    /// carries no evidence either way and is accepted.
    private func transcriptBelongsToArmedRun(_ transcript: SpacesDeviceTerminalTranscriptResult) -> Bool {
        guard let responseRunKey = TerminalSessionRuntimeState.runKey(for: transcript.runIdentity), let armedRunKey = localScrollbackRunKey else {
            return true
        }
        return responseRunKey == armedRunKey
    }

    /// Installs a fetched page: appended to the replay that asked for it, or replayed into a new one. The
    /// rows a gesture scrolled while the page was in flight are applied here, so a flick that started
    /// before the replay existed still lands where the finger left it.
    ///
    /// Replaying transcript bytes is libghostty-vt work measured in the tens of milliseconds for a page,
    /// so both the build and the append run off the main actor and only the install runs on it. The model
    /// is `@unchecked Sendable` for exactly this handover and is touched by nobody else while the detached
    /// task holds it.
    ///
    /// - Parameter isGestureInitiated: Whether a scroll gesture in motion asked for this page. It decides
    ///   what an empty read does to that gesture; see the empty-transcript path below.
    private func finishLoadingLocalScrollback(
        _ fetch: LocalScrollbackFetch, transcript: SpacesDeviceTerminalTranscriptResult, load: LocalScrollbackLoad, grid: TerminalLocalScrollbackGrid,
        theme: GhosttyThemeExport, appearance: ThemeAppearance, isGestureInitiated: Bool, stampsAtReadStart: [TerminalLiveFrameStamp]
    ) async {
        let generation = localScrollbackGeneration
        // A continuation the daemon could not serve as one comes back as a fresh suffix it flagged: the
        // transcript was head-trimmed (so the offset no longer names the bytes this replay ends with), or
        // the gap was wider than the page asked for. Either way these bytes do not follow the replay's own,
        // so they are replayed into a new model instead of appended to it.
        let appendsToReplay = fetch.fromByteOffset != nil && !transcript.isSuffixRebuild
        let compressed = transcript.compressedData
        let byteCount = transcript.byteCount
        let startByteOffset = transcript.startByteOffset
        let endByteOffset = transcript.totalBytes
        let requestedByteCount = fetch.maxBytes
        let fileIdentity = transcript.fileIdentity
        let runIdentity = transcript.runIdentity
        // Nothing to replay. That is definitive only for a session that has ended: its transcript is
        // complete, so an empty one means that run wrote nothing and never will. A live session is merely
        // ahead of its own output (a first frame painted before the child wrote a byte, or a read of an
        // `output.log` that does not exist yet), so it returns to `.idle`, the retryable state a failed read
        // leaves, and the next gesture reads again. `.idle` rather than a `.ready` empty replay is what
        // keeps that gesture's rows: an empty replay takes a delta with nothing to scroll and no deeper
        // history to page for, so the gesture would be swallowed. `hasAttemptedLocalScrollbackRead` stays
        // set, so the retry is the next gesture's rather than every later frame's. A continuation that
        // comes back empty is not this case: it appends nothing to a replay that is already built.
        if !appendsToReplay, byteCount == 0 {
            localScrollbackState = isEndedState ? .unavailable : .idle
            // A gesture-initiated read takes its gesture down with it, for the reason a failed one does:
            // the retryable `.idle` above leaves the rest of the pan or its momentum each starting another
            // read, and a live session is most often empty right after its first frame paints, so one
            // flick would pay for a burst of reads that all come back empty. Cancelling absorbs the rest
            // of the gesture; `noteScrollGestureBegan` starts the next one, which retries. A prefetch has
            // no gesture to cancel and stays retryable as it is.
            if isGestureInitiated { endLocalScrollGesture(reason: "empty_transcript") } else { leaveLocalScrollMode(reason: "empty_transcript") }
            return
        }
        // Hoisted out of the detached closure: the load struct itself is not what crosses the isolation
        // boundary, only the replay it is carrying, which is `@unchecked Sendable` for exactly this hop.
        let replayToExtend = load.model
        // The stamps at the read's start and the ring as it is now: a read on a slow link under streaming
        // output can outlast the ring, and the stamps inside the bytes it served would otherwise be gone.
        let stamps = liveFrameStamps.stamps(including: stampsAtReadStart)
        let installed: TerminalLocalScrollbackModel? = await Task.detached(priority: .userInitiated) {
            // The page travels as a raw DEFLATE stream. `deflate` refuses empty input, so a continuation
            // that returned nothing (the replay already ends at the transcript's end) carries an empty
            // field rather than a stream to inflate, and is appended as the no bytes it is. An empty read
            // that would build a replay rather than extend one never reaches here: it returned above.
            let bytes: Data
            if byteCount > 0 {
                guard let inflated = try? GhosttyRenderUpdateBodyCompression.inflate(compressed, expectedLength: byteCount) else { return nil }
                bytes = inflated
            } else {
                bytes = Data()
            }
            if appendsToReplay, let replayToExtend {
                return replayToExtend.append(bytes, transcriptEndByteOffset: endByteOffset, stamps: stamps) ? replayToExtend : nil
            }
            return TerminalLocalScrollbackModel(
                columns: grid.columns, rows: grid.rows, theme: theme, appearance: appearance, transcript: bytes,
                transcriptStartByteOffset: startByteOffset, transcriptEndByteOffset: endByteOffset, requestedByteCount: requestedByteCount,
                transcriptFileIdentity: fileIdentity, runIdentity: runIdentity, stamps: stamps)
        }.value
        // Building the replay is a suspension like any other: a discard (a run change, a grid change, an
        // appearance change, a stopped viewer) can have landed while it ran, and a replay built for state
        // this viewer has moved past must not install over the state that replaced it. `Task.isCancelled`
        // is checked alongside the generation match for the same reason it is in
        // `beginLoadingLocalScrollback`: this method runs on the load task's own cancellation, not a fresh
        // one, so a discard that lands mid-build is already visible here.
        guard !Task.isCancelled, generation == localScrollbackGeneration, case .loading(let load) = localScrollbackState else { return }
        guard let installed else {
            // The replay could not be built or extended. That is a local libghostty-vt failure, not a
            // transport one, so it is latched rather than retried on every gesture, and any screen drawn
            // from the previous replay goes back to the session's frames rather than freezing.
            localScrollbackState = .unavailable
            leaveLocalScrollMode(reason: "replay_unavailable")
            return
        }
        // The replay now holds everything the transcript held when the page was read. A live frame that
        // landed while the page was on the wire (the flag was cleared when the read went out) says the
        // session printed past that, and it is remembered rather than chased here: chasing it would restart
        // the fetch on every install, and on a session printing continuously the gesture would never be
        // applied at all. The next gesture takes the gap in as an ordinary continuation.
        let sessionPrintedDuringTheLoad = hasLiveFrameSinceLocalScrollbackRead
        hasLiveFrameSinceLocalScrollbackRead = false
        localScrollbackState = .ready(installed)
        if !appendsToReplay {
            // A new replay starts at libghostty-vt's own bottom, which is where a gesture that has not
            // moved yet belongs. A deeper page restores the distance from the bottom the user was already
            // at, which is what keeps the rows on screen still across that rebuild.
            installed.scrollToRowsFromBottom(fetch.restoreRowsFromBottom)
        }
        // The rewind a leave recorded while this load owned the replay's position, paid now that the install
        // has it. After the restore above rather than before it: the leave put the screen back on the
        // session's own bottom, so that is where the next gesture starts, whatever the page restored.
        if isLocalScrollbackRewindPending {
            isLocalScrollbackRewindPending = false
            installed.scrollToRowsFromBottom(0)
        }
        // The gesture these rows belong to was ended while the page was on the wire (a keystroke, a jump to
        // the bottom). The replay is kept, since its bytes are still this session's history, but its rows
        // are not painted over the screen the session has moved on to.
        if load.pendingDeltaRows != 0, !isScrollGestureCancelled {
            applyLocalScrollRows(load.pendingDeltaRows, model: installed)
        } else if !appendsToReplay, isShowingLocalScrollFrame {
            // A rebuilt replay is a different vt session showing the same rows, so a screen already drawn
            // from the replay it replaced has to be repainted from it even with no rows of its own to
            // apply. An append needs no repaint: Ghostty pins the viewport while output lands below it. A
            // rebuild that restored the newest row hands the screen back to the session's frames instead,
            // by the same rule a gesture that reaches the bottom follows.
            showLocalScrollPosition(installed, snapshot: installed.currentSnapshot())
        }
        // Only for a replay still installed: an apply that started another load left that load to decide
        // what it holds, and its own read covers the gap this flag describes.
        if case .ready = localScrollbackState { hasLiveFrameSinceLocalScrollbackRead = sessionPrintedDuringTheLoad }
    }

    func dismissLinkPreview() {
        invalidateLinkPreviewRequests()
        isPreparingLinkPreview = false
        linkPreviewErrorMessage = nil
        linkPreview = nil
    }

    /// Tap-to-dismiss for the link-open error and loopback notice banners. Unlike `dismissLinkPreview`,
    /// this never touches an in-flight preview request or an already-open preview: a failed link open
    /// never opened a sheet, so there is nothing else to tear down, and the caller (a banner's own
    /// dismiss button/tap) must not cancel a request or preview it knows nothing about.
    func dismissLinkBanners() {
        linkPreviewErrorMessage = nil
        linkNotice = nil
    }

    func dismissSafariLink() { safariLink = nil }

    /// Forwards the loopback port a link names from the session's host to this iPhone, then shows the page
    /// in the Safari cover. The URL opens unchanged unless the user picked another local port.
    ///
    /// The forward can take a while, so the result is dropped when a newer link open (or a reset) began
    /// meanwhile: it would otherwise present Safari or the clash alert over the newer link's UI. The
    /// forward itself stays, as it is harmless and a repeat of the link reuses it.
    private func openLoopbackLink(_ url: URL, localPort: Int?) async {
        let remotePort = url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
        let requestGeneration = beginLinkPreviewRequest()
        let outcome = await loopbackForwarding.forward(remotePort, localPort)
        guard !Task.isCancelled, isCurrentLinkPreviewRequest(requestGeneration) else { return }
        switch outcome {
        case .forwarded(let forward): safariLink = TerminalSafariLink(id: "forward-\(UUID().uuidString)", url: forward.rewritten(url))
        case .nothingListening(let deviceName, let remotePort):
            linkNotice = SpacesPortForwardOutcome.nothingListeningMessage(deviceName: deviceName, remotePort: remotePort)
        case .localPortInUse(let clash): portForwardClash = PortForwardClashPrompt(clash: clash, url: url)
        case .failed(let message): linkNotice = message
        }
    }

    /// The clash alert's "Use N": opens the same link through the suggested local port. Takes the prompt the
    /// alert was showing because the alert's own dismissal clears `portForwardClash` around the button.
    func usePortForwardClashSuggestion(_ prompt: PortForwardClashPrompt) async {
        guard let suggested = prompt.clash.suggestedLocalPort else { return }
        portForwardClash = nil
        await openLoopbackLink(prompt.url, localPort: suggested)
    }

    func dismissPortForwardClash() { portForwardClash = nil }

    /// The clash alert's "Show Ports".
    func showPortsFromClash() {
        portForwardClash = nil
        loopbackForwarding.showPorts()
    }

    func dismissPendingLinkConfirmation() { pendingLinkConfirmation = nil }

    func dismissBlockedLink() { blockedLink = nil }

    func copyLinkText(_ text: String) { selectionPasteboard.string = text }

    /// Open Link: routes the link, or hands the URL to the system, as the confirmation recorded.
    func openConfirmedLink(_ confirmation: TerminalLinkConfirmation) async {
        pendingLinkConfirmation = nil
        switch confirmation.destination {
        case .routedLink(let links): await openTerminalLink(links)
        case .systemURL(let url): openSystemURL(url)
        }
    }

    /// The one entry for a link the user tapped. A link that would open something asks first
    /// (`pendingLinkConfirmation`); a Spaces terminal link and a loopback link do not, since the first
    /// stays in the app and the second only shows its notice, and a link nothing would open does nothing.
    ///
    /// A hyperlink the program supplied (OSC 8) is vetted first by `SpacesUntrustedTerminalLink`, the
    /// policy the Mac applies. The phone never holds the session's files, so a file target is checked for
    /// shape here and the session's daemon resolver checks the file itself before anything is fetched.
    /// Text the terminal detected as a link skips the policy, as on the Mac.
    ///
    /// `tappedLinks` are candidates in preference order: more than one means the tap landed on a path
    /// the program wrapped itself, whose rejoined form comes first (see `TerminalHardWrappedLink`). The
    /// confirmation shows the first; opening resolves them in order and takes the first the session's
    /// host finds.
    func openTappedTerminalLink(_ tappedLinks: [String], kind: GhosttyMobileActionEvent.OpenURLKind) async {
        pendingLinkConfirmation = nil
        blockedLink = nil
        // A tap supersedes a link still loading from an earlier Open Link, so the late result cannot present over this tap's dialog.
        cancelAndClearLinkPreviewState()
        let links = tappedLinks.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let link = links.first else { return }
        let untrusted = SpacesUntrustedTerminalLink(link)
        let displayString = untrusted.displayString(fileLocation: .anotherDevice)
        var rawLink = link
        if kind == .osc8 {
            switch untrusted.decision(fileLocation: .anotherDevice) {
            case .deny(let reason):
                blockedLink = TerminalBlockedLink(reason: reason.message, displayString: displayString)
                return
            case .confirm(let url):
                pendingLinkConfirmation = TerminalLinkConfirmation(
                    title: TerminalLinkConfirmation.title(for: url, displayString: displayString), displayString: displayString,
                    destination: .systemURL(url))
                return
            case .allow(let url):
                // The classifier routes only web, file and Spaces links; mail goes to the system handler.
                if url.scheme?.lowercased() == "mailto" {
                    pendingLinkConfirmation = TerminalLinkConfirmation(
                        title: TerminalLinkConfirmation.title(for: url, displayString: displayString), displayString: displayString,
                        destination: .systemURL(url))
                    return
                }
                if url.isFileURL { rawLink = url.absoluteString }
            }
        }
        guard let route = SpacesDeviceTerminalLinkClassifier.route(for: rawLink) else { return }
        let title: String
        switch route {
        case .spacesTerminal, .loopbackURL:
            await openTerminalLink([rawLink])
            return
        case .webURL(let url): title = TerminalLinkConfirmation.title(for: url, displayString: displayString)
        case .fileLink(let raw): title = TerminalLinkConfirmation.title(forFileLink: raw, displayString: displayString)
        }
        pendingLinkConfirmation = TerminalLinkConfirmation(
            title: title, displayString: displayString, destination: .routedLink([rawLink] + links.dropFirst()))
    }

    /// Opens the first of `links` the session's host resolves; the rest are tried only when a resolve is
    /// refused (see `resolveTerminalLink(candidates:commandChannel:)`).
    func openTerminalLink(_ links: [String]) async {
        let candidates = links.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let normalizedLink = candidates.first else { return }
        // Route on the raw link text before touching the daemon: an unrecognized scheme (e.g.
        // `mailto:`) needs no round trip at all, and a loopback host (e.g. `http://localhost:3000`)
        // only makes sense on the session's host Mac, so both short-circuit without a resolve call or
        // preview sheet. `.webURL` and `.fileLink` still go through `resolveTerminalLink` below because
        // the daemon may classify an https URL as a previewable artifact (image/pdf/markdown/etc.)
        // rather than a plain web page.
        guard let route = SpacesDeviceTerminalLinkClassifier.route(for: normalizedLink) else {
            cancelAndClearLinkPreviewState()
            linkNotice = nil
            return
        }
        if case .loopbackURL(let url) = route {
            cancelAndClearLinkPreviewState()
            linkNotice = nil
            await openLoopbackLink(url, localPort: nil)
            return
        }
        if case .spacesTerminal(let deepLink) = route {
            // A spaces://terminal/… link tapped inside the terminal is an in-app navigation, not an
            // external artifact: focus the linked session through the same navigator RootTabView uses
            // for these links, instead of round-tripping to the daemon resolver (which rejects the scheme).
            cancelAndClearLinkPreviewState()
            linkNotice = nil
            onOpenTerminalDeepLink(deepLink)
            return
        }
        linkNotice = nil

        let requestGeneration = beginLinkPreviewRequest()
        isPreparingLinkPreview = true
        linkPreviewErrorMessage = nil
        defer { completeLinkPreviewRequest(requestGeneration) }

        do {
            let previewCommandChannel = bridgeClient.makeCommandChannel()
            defer { Task { await previewCommandChannel.close() } }
            let metadata = try await resolveTerminalLink(
                candidates: candidates, commandChannel: previewCommandChannel, requestGeneration: requestGeneration)
            try Task.checkCancellation()
            try ensureCurrentLinkPreviewRequest(requestGeneration)
            try await handleResolvedTerminalLink(metadata, commandChannel: previewCommandChannel, requestGeneration: requestGeneration)
        } catch {
            if error is TerminalLinkPreviewRequestError { return }
            if Task.isCancelled { return }
            guard isCurrentLinkPreviewRequest(requestGeneration) else { return }
            if handleAuthenticationFailure(error) { return }
            guard linkPreview == nil else { return }
            linkPreviewErrorMessage = error.localizedDescription
        }
    }

    /// Resolves each candidate in order and returns the first the host accepts, so a rejoined wrapped path
    /// that is not a file there falls through to the link as matched. Only a refusal moves on: a transport
    /// failure, a timeout, or an authentication failure would fail the next candidate the same way, so it
    /// ends the attempt. When every candidate is refused, the first candidate's refusal is thrown. A
    /// tap or Open Link that supersedes this one stops the remaining resolves.
    private func resolveTerminalLink(candidates: [String], commandChannel: SpacesDeviceAPICommandChannel, requestGeneration: UInt64) async throws
        -> SpacesDeviceTerminalLinkMetadata
    {
        var firstRefusal: Error?
        for link in candidates {
            try Task.checkCancellation()
            try ensureCurrentLinkPreviewRequest(requestGeneration)
            do {
                return try await bridgeClient.resolveTerminalLink(sessionID: session.id, link: link, commandChannel: commandChannel)
            } catch {
                guard Self.isHostRefusal(error) else { throw error }
                firstRefusal = firstRefusal ?? error
            }
        }
        throw firstRefusal ?? SpacesDeviceAPIClientError.requestFailed("The link couldn't be resolved.")
    }

    /// A transport problem the client reports as `.requestFailed` (a timeout message) cannot be told from a
    /// host refusal here, so it costs one more failed resolve before the first error shows. Accepted: it is
    /// rare and ends after the last candidate.
    private static func isHostRefusal(_ error: Error) -> Bool {
        guard SpacesDeviceAPIAuthentication.recoveryMessage(for: error) == nil, case SpacesDeviceAPIClientError.requestFailed = error else {
            return false
        }
        return true
    }

    // MARK: - Client selection

    /// A long press selected `word`; the finger still down extends it (`extendSelectionDrag`).
    func beginWordSelection(_ word: TerminalAbsoluteSelection) {
        cancelPendingSelectAll()
        isScrollGestureCancelled = false
        selectionState.beginWordSelection(word)
    }

    /// A finger took hold of one of the selection's handles.
    func beginSelectionHandleDrag(_ handle: TerminalSelectionHandle) {
        cancelPendingSelectAll()
        isScrollGestureCancelled = false
        selectionState.beginHandleDrag(handle)
    }

    /// The drag's finger is over `cell`, an absolute cell of the frame on screen.
    func extendSelectionDrag(to cell: TerminalAbsoluteCell) { selectionState.extendDrag(to: cell) }

    /// The finger lifted; the selection stays.
    func endSelectionDrag() {
        isSelectionAutoscrolling = false
        selectionState.endDrag()
    }

    /// A tap, or typing, ends the selection.
    func clearClientSelection() {
        cancelPendingSelectAll()
        isSelectionAutoscrolling = false
        selectionState.clear()
    }

    /// A press, drag or handle drag by the user replaces whatever selection they had, so a select-all
    /// still waiting on its read must not land over it. A pending copy stays: it copies the selection
    /// the user pressed copy on.
    private func cancelPendingSelectAll() { if pendingSelectionReplay?.request == .selectAll { pendingSelectionReplay = nil } }

    /// Whether the held drag has started scrolling the replay, so its first tick can catch the replay up
    /// the way the start of a pan does.
    @ObservationIgnored private var isSelectionAutoscrolling = false

    /// One row of a selection drag held past an edge, through the route a pan scrolls the replay by. It
    /// moves only this client's replay and never the program, which a wheel event on the alternate screen
    /// or under mouse tracking would reach; the alternate screen has no scrollback, so it does nothing
    /// there, as in Ghostty.
    func autoscrollSelection(towardOlderRows: Bool) {
        guard latestState?.renderSnapshot?.alternateScreenActive != true else { return }
        // A failed or empty read cancels the gesture it served, and a finger held at the edge ticks every
        // 15 ms, so honoring the cancel keeps each tick from starting another read that fails the same
        // way. The next selection drag (`beginWordSelection`, `beginSelectionHandleDrag`) lifts it.
        guard !isScrollGestureCancelled else { return }
        if !isSelectionAutoscrolling {
            isSelectionAutoscrolling = true
            // The first tick is a gesture start: it brings the replay up to date before the screen enters
            // it, so the rows scrolled onto sit directly above the live ones.
            if case .ready(let model) = localScrollbackState, hasLiveFrameSinceLocalScrollbackRead { loadLocalScrollbackContinuation(after: model) }
        }
        let deltaRows = towardOlderRows ? -1 : 1
        if localScrollbackContinuationTask != nil, !isShowingLocalScrollFrame {
            pendingAutoscrollRows += deltaRows
            return
        }
        scrollLocalReplay(deltaRows: deltaRows)
    }

    /// Rows autoscroll ticks asked for while a continuation read was in flight and the screen was not yet
    /// in the replay. The replay stays `.ready` during that network read but is missing the output the
    /// read is fetching, so scrolling it would jump by all of that output; the rows go to the caught-up
    /// replay instead (through the `.loading` state's pending rows, like a pan's), or scroll the replay
    /// as it is when the read installs nothing.
    @ObservationIgnored private var pendingAutoscrollRows = 0

    private func takePendingAutoscrollRows() -> Int {
        defer { pendingAutoscrollRows = 0 }
        return pendingAutoscrollRows
    }

    /// A continuation that fails leaves the replay as it was; the rows waiting on it scroll that.
    private func flushPendingAutoscrollRows() {
        let rows = takePendingAutoscrollRows()
        if rows != 0 { scrollLocalReplay(deltaRows: rows) }
    }

    /// Copies the selection's text and leaves the selection; with no selection it does nothing. The text
    /// is read from this client's replay (never the daemon), so it includes rows above the viewport.
    func copyClientSelection() {
        // Select-all then copy in quick succession: the selection does not exist until the replay
        // answers, so the copy waits on it and copies what it selects.
        if pendingSelectionReplay?.request == .selectAll {
            pendingSelectionReplay?.copyPasteboardChangeCount = selectionPasteboard.changeCount
            return
        }
        guard let selection = clientSelection else { return }
        startSelectionReplayRequest(.copy(selection, pasteboardChangeCount: selectionPasteboard.changeCount))
    }

    /// Selects everything the client can replay, by Ghostty's select-all rule, and copies nothing.
    func selectAll() { startSelectionReplayRequest(.selectAll) }

    private var selectionPasteboard: UIPasteboard { pasteboardOverrideForTesting ?? .general }

    /// Copy and select-all read their rows out of this client's own replay: the selection is this
    /// client's, in absolute rows, and the replay is the only copy of the history above the viewport it
    /// holds. The replay may not exist yet, may trail the live frame, or may not reach back to the
    /// selection's first row, so the request walks the planner's steps (shared with the Mac pane) one
    /// read at a time until the replay can answer.
    private func startSelectionReplayRequest(_ request: TerminalSelectionReplayRequest) {
        pendingSelectionReplay = TerminalPendingSelectionReplay(request: request, liveStamps: liveFrameStamps)
        advanceSelectionRequest()
    }

    private func scheduleSelectionRequestAdvance() { Task { @MainActor [weak self] in self?.advanceSelectionRequest() } }

    private func advanceSelectionRequest() {
        guard var pending = pendingSelectionReplay else { return }
        // A load or continuation in flight owns the replay; its exit moves the state and re-plans.
        if case .loading = localScrollbackState { return }
        if localScrollbackContinuationTask != nil { return }
        var model: TerminalLocalScrollbackModel?
        var isUnavailable = false
        switch localScrollbackState {
        case .ready(let readyModel): model = readyModel
        case .idle, .loading: break
        case .unavailable: isUnavailable = true
        }
        let step = pending.progress.nextStep(model: model, liveStamps: liveFrameStamps, replayIsUnavailable: isUnavailable)
        pendingSelectionReplay = pending
        switch step {
        case .abandon: pendingSelectionReplay = nil
        case .format:
            pendingSelectionReplay = nil
            guard let model else { return }
            formatSelectionRequest(pending.request, from: model)
            if let changeCount = pending.copyPasteboardChangeCount, let selection = clientSelection {
                formatSelectionRequest(.copy(selection, pasteboardChangeCount: changeCount), from: model)
            }
        case .readFirstPage:
            beginLoadingLocalScrollback(
                .suffix(maxBytes: TerminalScrollbackBudget.initialLocalScrollbackPageBytes),
                load: LocalScrollbackLoad(pendingDeltaRows: 0, model: nil), isGestureInitiated: false)
        case .readWholeBudget:
            beginLoadingLocalScrollback(
                .suffix(maxBytes: TerminalScrollbackBudget.defaultMaxBytes, restoreRowsFromBottom: model?.rowsFromBottom ?? 0),
                load: LocalScrollbackLoad(pendingDeltaRows: 0, model: nil), isGestureInitiated: false)
        case .readContinuation:
            guard let model else { return }
            loadLocalScrollbackContinuation(after: model)
        }
    }

    private func formatSelectionRequest(_ request: TerminalSelectionReplayRequest, from model: TerminalLocalScrollbackModel) {
        switch request {
        case .copy(let selection, let pasteboardChangeCount):
            guard selectionPasteboard.changeCount == pasteboardChangeCount,
                let text = TerminalSelectionReplayPlanner.copyText(for: selection, in: model)
            else { return }
            selectionPasteboard.string = text
        case .selectAll: selectionState.replace(with: TerminalSelectionReplayPlanner.selectAllSelection(in: model))
        }
    }

    /// A live frame reached this client, whether or not it is painted. Its epoch ends a selection made
    /// in the previous live epoch, and its stamp lines the replay up with the host's rows.
    private func noteLiveFrame(_ frame: GhosttyRenderFrame) {
        selectionState.noteLiveFrameEpoch(frame.snapshot.historyEpoch)
        guard let stamp = TerminalLiveFrameStamp(frame: frame) else { return }
        liveFrameStamps.record(stamp)
        // A replay already at the file's end can only be lined up by a stamp that arrives after its last
        // write, so every frame gets the chance. Only a replay this model holds: one a load is building
        // belongs to that load until it installs.
        if case .ready(let model) = localScrollbackState { model.align(with: liveFrameStamps.stamps) }
    }

    /// The frame on screen changed. A selection of another history epoch names rows that frame does not
    /// number the same way, so it ends. This is also what ends a selection when the session's run
    /// changes: a relaunch mints a new incarnation, which the host folds into every frame's epoch.
    private func endClientSelectionNotInShownEpoch() {
        guard clientSelection != nil, let epoch = (ownerRenderEpoch?.bootstrapSnapshot ?? endedRender?.snapshot)?.historyEpoch else { return }
        selectionState.noteShownFrameEpoch(epoch)
    }

    func recordRenderedText(_ text: String) {
        guard isOwner, let ownerRenderEpochState else { return }
        guard Self.hasVisibleRenderedContent(text) else { return }
        guard reportedOwnerNonblankEpochID != ownerRenderEpochState.id else { return }
        reportedOwnerNonblankEpochID = ownerRenderEpochState.id
        logPerformanceEvent(
            name: "owner_first_nonblank_render", count: text.utf8.count,
            attributes: ["epoch_id": ownerRenderEpochState.id, "render_mode": renderMode])
    }

    private func bufferInputText(_ text: String) {
        bufferedInputText.append(text)
        guard text.count != 1 else {
            flushBufferedInputText()
            return
        }
        bufferedInputFlushTask?.cancel()
        bufferedInputFlushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.inputBatchDelay)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.flushBufferedInputTextFromTask() }
        }
    }

    private func flushBufferedInputTextFromTask() {
        guard !bufferedInputText.isEmpty else { return }
        flushBufferedInputText()
    }

    private func flushBufferedInputText() {
        bufferedInputFlushTask?.cancel()
        bufferedInputFlushTask = nil
        let text = bufferedInputText
        bufferedInputText.removeAll(keepingCapacity: true)
        guard !text.isEmpty else { return }
        enqueueInputSend(kind: "send_text", detail: text) { [weak self, text] in
            guard let self else { return }
            try await self.performSendTextRequest(text)
        }
    }

    private func performSendTextRequest(_ text: String, appendNewline: Bool = false, asPaste: Bool = false) async throws {
        let context = TerminalCommandContext(sessionID: session.id, clientID: remoteClient.id, ownerEpoch: currentOwnerEpoch)
        try await performRequestUsingInputChannel { [bridgeClient, context, appendNewline, asPaste] commandChannel in
            try await bridgeClient.sendText(
                context: context, text: text, appendNewline: appendNewline, asPaste: asPaste, timeout: Self.inputRequestTimeout,
                commandChannel: commandChannel)
        }
    }

    private func performSendKeyRequest(_ key: String) async throws {
        let context = TerminalCommandContext(sessionID: session.id, clientID: remoteClient.id, ownerEpoch: currentOwnerEpoch)
        if TerminalKeyInput.hostAction(for: key) == .clearScreenAndScrollback {
            try await performRequestUsingInputChannel { [bridgeClient, context] commandChannel in
                try await bridgeClient.clearScreen(context: context, timeout: Self.inputRequestTimeout, commandChannel: commandChannel)
            }
            return
        }
        try await performRequestUsingInputChannel { [bridgeClient, context] commandChannel in
            try await bridgeClient.sendKey(context: context, key: key, timeout: Self.inputRequestTimeout, commandChannel: commandChannel)
        }
    }

    private func performSendScrollRequest(horizontal: Double, vertical: Double, scrollMods: Int32, pointerPosition: TerminalScrollPointerPosition?)
        async throws
    {
        let context = TerminalCommandContext(sessionID: session.id, clientID: remoteClient.id, ownerEpoch: currentOwnerEpoch)
        try await performRequestUsingInputChannel { [bridgeClient, context] commandChannel in
            try await bridgeClient.scroll(
                context: context, horizontal: horizontal, vertical: vertical, scrollMods: scrollMods == 0 ? nil : scrollMods,
                pointerPosition: pointerPosition, timeout: Self.inputRequestTimeout, commandChannel: commandChannel)
        }
    }

    private func performMouseButtonRequest(button: UInt8, pressed: Bool, pointerPosition: TerminalScrollPointerPosition) async throws {
        let context = TerminalCommandContext(sessionID: session.id, clientID: remoteClient.id, ownerEpoch: currentOwnerEpoch)
        try await performRequestUsingInputChannel { [bridgeClient, context] commandChannel in
            try await bridgeClient.mouseButton(
                context: context, button: button, pressed: pressed, pointerPosition: pointerPosition, timeout: Self.inputRequestTimeout,
                commandChannel: commandChannel)
        }
    }

    private func performMouseMotionRequest(pointerPosition: TerminalScrollPointerPosition) async throws {
        let context = TerminalCommandContext(sessionID: session.id, clientID: remoteClient.id, ownerEpoch: currentOwnerEpoch)
        try await performRequestUsingInputChannel { [bridgeClient, context, pointerPosition] commandChannel in
            try await bridgeClient.mouseMotion(
                context: context, pointerPosition: pointerPosition, timeout: Self.inputRequestTimeout, commandChannel: commandChannel)
        }
    }

    private func performScrollToBottomRequest() async throws {
        let context = TerminalCommandContext(sessionID: session.id, clientID: remoteClient.id, ownerEpoch: currentOwnerEpoch)
        try await performRequestUsingInputChannel { [bridgeClient, context] commandChannel in
            try await bridgeClient.scrollToBottom(context: context, timeout: Self.inputRequestTimeout, commandChannel: commandChannel)
        }
    }

    private func enqueueCoalescedScrollBatch(_ batch: TerminalScrollCoalescer.Batch, onFinished: @escaping TerminalScrollCoalescer.FinishHandler) {
        let detail = "\(batch.horizontal),\(batch.vertical)"
        enqueueInputSend(kind: "send_scroll", detail: detail, onDiscarded: { await MainActor.run { onFinished() } }) { [weak self, batch] in
            guard let self else {
                await MainActor.run { onFinished() }
                return
            }
            defer { Task { @MainActor in onFinished() } }
            try await self.performSendScrollRequest(
                horizontal: batch.horizontal, vertical: batch.vertical, scrollMods: batch.scrollMods, pointerPosition: batch.pointerPosition)
        }
    }

    private func performRequestUsingInputChannel(_ request: @escaping @Sendable (SpacesDeviceAPICommandChannel) async throws -> Void) async throws {
        do { try await request(commandChannel) } catch {
            // A cancellation classifies as transient (it must never banner) but is not a transport
            // fault, so it must not spend a channel rebuild and a retry on a send nobody still wants.
            guard !(error is CancellationError), Self.isTransientInputTransportError(error) else { throw error }
            replaceCommandChannel()
            try await Task.sleep(for: .milliseconds(120))
            try await request(commandChannel)
        }
    }

    private func enqueueInputSend(
        kind: String, detail: String, supersedable: Bool = false, onDiscarded: (@Sendable () async -> Void)? = nil,
        _ request: @escaping @Sendable () async throws -> Void
    ) {
        let enqueuedAt = Date()
        logPerformanceEvent(name: "input_command_enqueue", count: detail.utf8.count, attributes: inputCommandAttributes(kind: kind, detail: detail))
        // Pulsed here, at enqueue time, rather than from inside the queued closure below: the serial
        // queue can already be blocked on an earlier stalled send, in which case this closure would not
        // reach its own MainActor step until that earlier item finishes (or forever, if it never does).
        // The pulse is acknowledging THIS keystroke's attempt, so it has to read `isConnectionBannerVisible`
        // and fire synchronously against the state the model is in right now, not whatever the banner's
        // visibility happens to be once this item eventually reaches the head of the queue.
        pulseConnectionBannerIfVisible()
        inputSendQueue.enqueue(
            priority: .userInitiated, supersedable: supersedable,
            operation: { [weak self, enqueuedAt] in
                guard let self, !Task.isCancelled else {
                    // The queue only reports a discard for an operation it never entered. An
                    // operation that bails out here (self gone, or cancelled before running the
                    // request) never runs `request()`, so its `defer` never releases the scroll
                    // batch's slot; from the caller's point of view this is the same discard.
                    await onDiscarded?()
                    return
                }
                let rpcStartedAt = Date()
                do {
                    await MainActor.run {
                        self.logPerformanceEvent(
                            name: "input_command_rpc_begin", elapsedMS: TerminalPerformance.elapsedMS(since: enqueuedAt), count: detail.utf8.count,
                            attributes: self.inputCommandAttributes(kind: kind, detail: detail))
                        self.writeE2EEventIfNeeded(kind: "\(kind)_begin", detail: detail)
                    }
                    try await request()
                    let rpcMS = TerminalPerformance.elapsedMS(since: rpcStartedAt)
                    await MainActor.run {
                        if self.isOwner {
                            self.hasConfirmedOwnerInputReadiness = true
                            self.isInputSurfaceReady = true
                        }
                        var attributes = self.inputCommandAttributes(kind: kind, detail: detail)
                        attributes["success"] = "1"
                        self.logPerformanceEvent(name: "input_command_rpc_end", elapsedMS: rpcMS, count: detail.utf8.count, attributes: attributes)
                        self.writeE2EEventIfNeeded(kind: "\(kind)_success", detail: detail)
                    }
                } catch {
                    let rpcMS = TerminalPerformance.elapsedMS(since: rpcStartedAt)
                    await MainActor.run {
                        var attributes = self.inputCommandAttributes(kind: kind, detail: detail)
                        attributes["success"] = "0"
                        attributes["error"] = Self.sanitizedPerformanceDetail(error.localizedDescription)
                        self.logPerformanceEvent(name: "input_command_rpc_end", elapsedMS: rpcMS, count: detail.utf8.count, attributes: attributes)
                        self.writeE2EEventIfNeeded(kind: "\(kind)_failure", detail: "\(detail) :: \(error.localizedDescription)")
                        self.handleInputSendError(error)
                    }
                }
            }, onDiscarded: onDiscarded)
    }

    private func inputCommandAttributes(kind: String, detail: String) -> [String: String] {
        ["input_kind": kind, "input_bytes": String(detail.utf8.count)]
    }

    /// Bumps `connectionBannerPulseCount` when the banner is visible, so `TerminalDetailView` can pulse
    /// it on every input send attempt. Called once per attempt, from `enqueueInputSend` at the moment the
    /// send is enqueued, not from inside the queued closure, so a keystroke pulses immediately even
    /// while the serial queue is still stuck behind an earlier, unresolved send.
    private func pulseConnectionBannerIfVisible() {
        guard isConnectionBannerVisible else { return }
        connectionBannerPulseCount &+= 1
    }

    private func handleInputSendError(_ error: Error) {
        // A stopping viewer is what cancelled this send, so whatever it failed with is the exit's own
        // doing rather than news the user can act on.
        guard !isStopping else { return }
        let isAllCandidatesUnreachable = Self.isAllCandidatesUnreachableError(error)
        let isTransportFailureEvidence: Bool = {
            if isAllCandidatesUnreachable || Self.isConnectionLevelInputTransportError(error) { return true }
            if case SpacesDeviceAPIClientError.requestTimedOut = error { return true }
            return false
        }()
        if isTransportFailureEvidence, connectionStage != .connected {
            // The gate is on the tracker's stage, not on `streamHandle`: `connect()` installs the handle
            // as soon as `subscribe` returns, which is before the dial completes and long before a frame
            // arrives, so a handle can be non-nil while an automatic redial is still in flight and the
            // link is not actually back. The tracker's stage is the single source of truth for whether
            // the link is already reported down (it leaves `.connected` on `streamLost()` and returns
            // only on `frameReceived()`), so `stage != .connected` covers both a reconnect armed and a
            // redial already in flight. A repeat failure in either case adds no reconnect: re-routing it
            // through `handleDisconnect` would advance the stage 2 ladder and replace the pending timer
            // on every keystroke, postponing the very redial that would recover. It still drops the
            // queued input, since every send behind this one is addressed to a link already known to be
            // down (mirrors Mac's `reportFailedInputSend`: discarding starts from the next send that
            // fails over a connection confirmed down). The one exception mirrors Mac as well: every
            // candidate refusing THIS send while the tracker is still at stage 1 is conclusive stage 2
            // evidence, so it escalates. That escalation is routed through `tearDownStream(reportingLoss:)`
            // rather than calling `registerUnreachableConnectionAttempt()`/`scheduleReconnect` directly,
            // because a redial may already have installed a handle here: `tearDownStream` cancels it
            // before `handleDisconnect` (which already recognizes `allCandidatesUnreachable`) performs the
            // same register-and-schedule. Without that cancel, `scheduleReconnect`'s generation bump would
            // leave the in-flight connection open and never torn down, the same leak `retryConnection()`'s
            // comment describes. Once already `.unreachable` it is only a repeat.
            if isAllCandidatesUnreachable, connectionStage == .reconnecting {
                Task { [weak self] in await self?.tearDownStream(reportingLoss: error) }
            }
            cancelQueuedInputSends()
            return
        }
        if isAllCandidatesUnreachable {
            // The racing command-channel connect tried every candidate address and none answered: unlike
            // a bare request timeout, that is conclusive stage 2 evidence on its own, not something to
            // corroborate first. Tear the live stream down and route through the same disconnect path a
            // lost stream uses, so the escalation and grace/backoff bookkeeping stay in one place, rather
            // than swallowing it below as merely transient. Mirrors Mac's
            // `DeviceTerminalSessionStateModel.reportFailedInputSend` returning `true`, which
            // `RemoteGhosttySessionHost.reportInputFailure` then answers by dropping the queued input
            // backlog: every send still waiting behind this one was addressed to a link this failure just
            // proved is gone, so let it drop rather than deliver stale keystrokes once a new stream is up.
            Task { [weak self] in await self?.tearDownStream(reportingLoss: error) }
            cancelQueuedInputSends()
            return
        }
        guard !Self.isTransientInputTransportError(error) else {
            // A bare request timeout on a connection the tracker still believes is healthy is
            // inconclusive by itself (unlike the other transient shapes here, which are already
            // stronger evidence of a lost link); corroborate with a pinned ping before deciding.
            if case SpacesDeviceAPIClientError.requestTimedOut = error, connectionStage == .connected {
                startInputTimeoutCorroborationProbe()
                return
            }
            // A connection-level failure on the retried send (a reset, a refused or aborted connection, a
            // broken pipe, a raw POSIX-level timeout) is conclusive evidence the link itself is down, not
            // merely a slow round trip: mirrors Mac's `reportFailedInputSend`, which tears the stream down
            // immediately for this shape instead of leaving it to the corroboration probe above or the
            // stream's own silence watchdog. The real error is what reaches `tearDownStream`, never a
            // synthesized `allCandidatesUnreachable`, so `handleDisconnect` reads this as stage 1 loss
            // evidence only; `allCandidatesUnreachable` above stays the only stage 2 evidence. Every other
            // transient shape here (a cancelled send, a full send buffer, a bad local file descriptor) is
            // not network evidence at all and stays silently swallowed: the stream's own
            // `onDisconnect`/reconnect path is what surfaces an actual lost link.
            guard Self.isConnectionLevelInputTransportError(error) else { return }
            Task { [weak self] in await self?.tearDownStream(reportingLoss: error) }
            cancelQueuedInputSends()
            return
        }
        if routeInputSendRecovery(error) { return }
        errorMessage = error.localizedDescription
    }

    private func routeInputSendRecovery(_ error: Error) -> Bool {
        if handleAuthenticationFailure(error) { return true }
        if Self.isTerminalNoLongerLiveError(error) {
            Task { [weak self] in await self?.recoverEndedStateAfterTerminalStopped(error, reason: "input_terminal_stopped") }
            return true
        }
        return false
    }

    private func handleResolvedTerminalLink(
        _ metadata: SpacesDeviceTerminalLinkMetadata, commandChannel: SpacesDeviceAPICommandChannel?, requestGeneration: UInt64
    ) async throws {
        try ensureCurrentLinkPreviewRequest(requestGeneration)
        switch metadata.source {
        case .externalURL:
            guard let externalURLValue = metadata.externalURL, let url = URL(string: externalURLValue) else {
                throw SpacesDeviceAPIClientError.requestFailed("The terminal link URL is invalid.")
            }
            guard let artifactKind = metadata.artifactKind else {
                // No previewable artifact kind: this is a plain web page, so it opens in an in-app
                // Safari sheet, which carries persistent cookies and autofill unlike the isolated
                // preview web view used for the artifact kinds below.
                try ensureCurrentLinkPreviewRequest(requestGeneration)
                linkPreviewErrorMessage = nil
                linkPreview = nil
                safariLink = TerminalSafariLink(id: metadata.id, url: url)
                return
            }
            guard !exceedsTextPreviewSizeCap(artifactKind: artifactKind, metadata: metadata) else {
                linkPreviewErrorMessage = "\(metadata.displayName) is too large to preview on this device."
                return
            }
            let localURL = try await downloadExternalPreview(
                metadata: metadata, url: url, artifactKind: artifactKind, requestGeneration: requestGeneration)
            try ensureCurrentLinkPreviewRequest(requestGeneration)
            linkPreviewErrorMessage = nil
            linkPreview = TerminalLinkPreview(
                id: metadata.id, title: metadata.displayName, kind: artifactKind, content: Self.previewContent(for: artifactKind, fileURL: localURL))
        case .localFile:
            guard let artifactKind = metadata.artifactKind else {
                throw SpacesDeviceAPIClientError.requestFailed("Only image, video, PDF, Markdown, text, and HTML files can be previewed on iOS.")
            }
            guard !exceedsTextPreviewSizeCap(artifactKind: artifactKind, metadata: metadata) else {
                linkPreviewErrorMessage = "\(metadata.displayName) is too large to preview on this device."
                return
            }
            let localURL = try await downloadLocalPreview(metadata: metadata, commandChannel: commandChannel, requestGeneration: requestGeneration)
            try ensureCurrentLinkPreviewRequest(requestGeneration)
            linkPreviewErrorMessage = nil
            linkPreview = TerminalLinkPreview(
                id: metadata.id, title: metadata.displayName, kind: artifactKind, content: Self.previewContent(for: artifactKind, fileURL: localURL))
        }
    }

    /// Maps a resolved artifact kind to the preview content case: image/video/pdf preview through
    /// QuickLook; text/markdown/html get dedicated renderers instead of QuickLook's generic file
    /// preview. Applies identically to local-file and downloaded-external artifacts.
    private static func previewContent(for artifactKind: SpacesDeviceTerminalLinkArtifactKind, fileURL: URL) -> TerminalLinkPreviewContent {
        switch artifactKind {
        case .image, .video, .pdf: return .quickLook(fileURL)
        case .text: return .text(fileURL)
        case .markdown: return .markdown(fileURL)
        case .html: return .htmlFile(fileURL)
        }
    }

    /// Metadata byte counts reject oversized text-family local files before transfer. External text
    /// files are measured after download and before they move into the preview cache.
    private func exceedsTextPreviewSizeCap(artifactKind: SpacesDeviceTerminalLinkArtifactKind, metadata: SpacesDeviceTerminalLinkMetadata) -> Bool {
        guard Self.isTextFamilyArtifact(artifactKind), let byteCount = metadata.byteCount else { return false }
        return byteCount > Self.textPreviewByteCountLimit
    }

    private func exceedsTextPreviewSizeCap(artifactKind: SpacesDeviceTerminalLinkArtifactKind, fileURL: URL) throws -> Bool {
        guard Self.isTextFamilyArtifact(artifactKind) else { return false }
        guard let byteCount = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return Int64(byteCount) > Self.textPreviewByteCountLimit
    }

    private nonisolated static func isTextFamilyArtifact(_ kind: SpacesDeviceTerminalLinkArtifactKind) -> Bool {
        switch kind {
        case .text, .markdown, .html: return true
        case .image, .video, .pdf: return false
        }
    }

    private func downloadExternalPreview(
        metadata: SpacesDeviceTerminalLinkMetadata, url: URL, artifactKind: SpacesDeviceTerminalLinkArtifactKind, requestGeneration: UInt64
    ) async throws -> URL {
        try ensureCurrentLinkPreviewRequest(requestGeneration)
        let downloadTask = Task { try await remoteMediaDownloader(url, artifactKind) }
        externalLinkPreviewDownloadTask = downloadTask
        defer { if isCurrentLinkPreviewRequest(requestGeneration) { externalLinkPreviewDownloadTask = nil } }

        let downloadedURL: URL
        do { downloadedURL = try await downloadTask.value } catch {
            if error is CancellationError { throw TerminalLinkPreviewRequestError.stale }
            throw error
        }
        var didMoveDownloadedFile = false
        defer { if !didMoveDownloadedFile { try? FileManager.default.removeItem(at: downloadedURL) } }
        try ensureCurrentLinkPreviewRequest(requestGeneration)
        if try exceedsTextPreviewSizeCap(artifactKind: artifactKind, fileURL: downloadedURL) {
            throw SpacesDeviceAPIClientError.requestFailed("\(metadata.displayName) is too large to preview on this device.")
        }
        try ensureCurrentLinkPreviewRequest(requestGeneration)
        let localURL = try previewCacheURL(for: metadata)
        try ensureCurrentLinkPreviewRequest(requestGeneration)
        try? FileManager.default.removeItem(at: localURL)
        try ensureCurrentLinkPreviewRequest(requestGeneration)
        try FileManager.default.moveItem(at: downloadedURL, to: localURL)
        didMoveDownloadedFile = true
        try ensureCurrentLinkPreviewRequest(requestGeneration)
        cleanupStalePreviewCache()
        return localURL
    }

    /// Downloads a local-file terminal link's contents into the preview cache using the shared chunked
    /// transfer helper. Per-chunk cancellation runs through `Task.checkCancellation()` inside the helper,
    /// driven by running the download as its own cancellable `Task` that `invalidateLinkPreviewRequests()`
    /// interrupts mid-transfer, the same way it already interrupts an in-flight external download. The
    /// generation check after the transfer completes stays as an explicit guard so a request superseded in
    /// the instant between the last chunk and this function returning still can't publish a stale preview.
    private func downloadLocalPreview(
        metadata: SpacesDeviceTerminalLinkMetadata, commandChannel: SpacesDeviceAPICommandChannel?, requestGeneration: UInt64
    ) async throws -> URL {
        try ensureCurrentLinkPreviewRequest(requestGeneration)
        let localURL = try previewCacheURL(for: metadata)
        let temporaryURL = temporaryPreviewDownloadURL(for: localURL)
        var didMoveTemporaryFile = false
        defer { if !didMoveTemporaryFile { try? FileManager.default.removeItem(at: temporaryURL) } }

        let downloadTask = Task { [bridgeClient, sessionID = session.id] in
            try await SpacesDeviceTerminalLinkChunkTransfer.download(linkID: metadata.id, expectedByteCount: metadata.byteCount, to: temporaryURL) {
                offset, limit in
                try await bridgeClient.readTerminalLinkChunk(
                    sessionID: sessionID, linkID: metadata.id, offset: offset, limit: limit, commandChannel: commandChannel)
            }
        }
        localLinkPreviewDownloadTask = downloadTask
        defer { if isCurrentLinkPreviewRequest(requestGeneration) { localLinkPreviewDownloadTask = nil } }

        do { _ = try await downloadTask.value } catch {
            if error is CancellationError { throw TerminalLinkPreviewRequestError.stale }
            throw error
        }

        try ensureCurrentLinkPreviewRequest(requestGeneration)
        try? FileManager.default.removeItem(at: localURL)
        try FileManager.default.moveItem(at: temporaryURL, to: localURL)
        didMoveTemporaryFile = true
        cleanupStalePreviewCache()
        return localURL
    }

    private func previewCacheURL(for metadata: SpacesDeviceTerminalLinkMetadata) throws -> URL {
        try FileManager.default.createDirectory(at: linkPreviewCacheDirectory, withIntermediateDirectories: true)
        let fallbackExtension = URL(fileURLWithPath: metadata.displayName).pathExtension
        let fileExtension = SpacesDeviceTerminalLinkClassifier.preferredFilenameExtension(
            contentType: metadata.contentType, fallback: fallbackExtension)
        let identity = Data("\(session.id)\u{0}\(metadata.id)".utf8)
        let digest = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        return linkPreviewCacheDirectory.appendingPathComponent("\(digest).\(fileExtension)")
    }

    private func temporaryPreviewDownloadURL(for cacheURL: URL) -> URL {
        cacheURL.deletingLastPathComponent().appendingPathComponent(".\(cacheURL.lastPathComponent).\(UUID().uuidString).download")
    }

    private func beginLinkPreviewRequest() -> UInt64 {
        linkPreviewRequestGeneration &+= 1
        cancelLinkPreviewDownloads()
        return linkPreviewRequestGeneration
    }

    private func invalidateLinkPreviewRequests() {
        linkPreviewRequestGeneration &+= 1
        cancelLinkPreviewDownloads()
    }

    private func cancelAndClearLinkPreviewState() {
        invalidateLinkPreviewRequests()
        isPreparingLinkPreview = false
        linkPreviewErrorMessage = nil
        linkPreview = nil
        safariLink = nil
    }

    private func cancelLinkPreviewDownloads() {
        externalLinkPreviewDownloadTask?.cancel()
        externalLinkPreviewDownloadTask = nil
        localLinkPreviewDownloadTask?.cancel()
        localLinkPreviewDownloadTask = nil
    }

    private func completeLinkPreviewRequest(_ requestGeneration: UInt64) {
        guard isCurrentLinkPreviewRequest(requestGeneration) else { return }
        isPreparingLinkPreview = false
    }

    private func isCurrentLinkPreviewRequest(_ requestGeneration: UInt64) -> Bool { linkPreviewRequestGeneration == requestGeneration }

    private func ensureCurrentLinkPreviewRequest(_ requestGeneration: UInt64) throws {
        guard isCurrentLinkPreviewRequest(requestGeneration) else { throw TerminalLinkPreviewRequestError.stale }
    }

    private func cleanupStalePreviewCache(now: Date = Date()) {
        guard
            let files = try? FileManager.default.contentsOfDirectory(
                at: linkPreviewCacheDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        for file in files {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
            guard let modifiedAt = values?.contentModificationDate, modifiedAt < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Drops this viewer's command connection and dials a new one. The transport caches its pinned-TLS
    /// connection for the channel's life, so a connection that failed mid-request stays failed until it is
    /// replaced; this is that replacement, and the input retry above is its only caller. A takeover needs
    /// none of it: the channel carries no ownership of its own, since every request names its client ID and
    /// owner epoch, so replacing a warm connection after a successful takeover only costs another dial.
    private func replaceCommandChannel() {
        let previousChannel = commandChannel
        commandChannel = bridgeClient.makeCommandChannel()
        trace("replace_command_channel")
        Task { await previousChannel.close() }
    }

    // MARK: Connection banner

    /// Copies `connectionStageTracker`'s two fields into the `@Observable` properties SwiftUI watches,
    /// and, only on an actual change, writes the E2E dump events a mobile E2E script asserts on. Every
    /// tracker mutation in this file is followed immediately by a call to this; nothing reads
    /// `connectionStageTracker` directly outside this pair.
    private func syncConnectionStageObservables() {
        let stage = connectionStageTracker.stage
        let bannerVisible = connectionStageTracker.isBannerVisible
        let stageChanged = connectionStage != stage
        let bannerChanged = isConnectionBannerVisible != bannerVisible
        if stageChanged {
            connectionStage = stage
            writeE2EEventIfNeeded(kind: "connection_stage", detail: String(describing: stage))
        }
        if bannerChanged {
            isConnectionBannerVisible = bannerVisible
            writeE2EEventIfNeeded(kind: bannerVisible ? "connection_banner_visible" : "connection_banner_hidden", detail: nil)
        }
        // One perf event per observable change, banner included: the grace expiry that shows the banner
        // changes nothing about the stage, and the interval the user actually saw the banner is what the
        // handoff report reads from this event.
        if stageChanged || bannerChanged {
            logPerformanceEvent(name: "connection_stage", attributes: ["stage": String(describing: stage), "banner": bannerVisible ? "1" : "0"])
        }
    }

    /// Any frame at all on `generation`'s stream is proof that attempt's connection is up, called from
    /// the stream's `onEvent` closure for every payload, not just the first after a loss. The perf event
    /// fires only the first time for this attempt, which is what makes it `stream_first_frame` rather
    /// than a per-payload event.
    ///
    /// This is also where a stage 2 race is decided: the first attempt to deliver a frame is the one that
    /// actually reached the device, so it becomes the viewer's stream and every other live attempt is
    /// retired and cancelled here, synchronously, before the payload behind this call reaches the
    /// reduction pipeline. A loser therefore contributes nothing after this point: its later payloads and
    /// its disconnect both fail `isCurrentConnect` on arrival.
    /// Answers whether this payload is the first one this subscription has delivered, which is what makes
    /// it causally later than everything this client asked the daemon for before the stream was opened.
    @discardableResult private func registerLiveStreamFrame(for generation: UInt64) -> Bool {
        guard let attempt = connectAttempts[generation] else { return false }
        // Only a live attempt's frame counts, which is why this sits below the membership guard: a
        // retired attempt's late frame proves nothing and must not make a suspended failure handler
        // believe it was overtaken.
        liveStreamFrameCount &+= 1
        if !attempt.deliveredFrame {
            // The very first frame can arrive on this actor before `connect()` resumes from `subscribe`
            // and installs the handle that names the dialed host. The elapsed time is taken here, at the
            // frame; the event waits for the handle (`connect()` emits it), since guessing the host would
            // mislabel a failover to a secondary address in the handoff report.
            let elapsedMS = DevicePerformanceLog.elapsedMS(sinceUptimeNanoseconds: attempt.beginUptimeNanoseconds)
            if let host = attempt.connectedHost {
                logPerformanceEvent(name: "stream_first_frame", elapsedMS: elapsedMS, attributes: ["host": host])
            } else {
                attempt.firstFrameElapsedMSAwaitingHost = elapsedMS
            }
        }
        let isFirstPayload = !attempt.deliveredFrame
        attempt.deliveredFrame = true
        streamAttemptGeneration = generation
        for losingGeneration in Array(connectAttempts.keys) where losingGeneration != generation { retireConnectAttempt(losingGeneration) }
        clearConnectionOutage()
        return isFirstPayload
    }

    /// Used both when a live stream frame proves the connection itself
    /// recovered (`registerLiveStreamFrame`) and when the session's final, already-ended state is learned
    /// (`applyReducedState`'s `isEndedState` transition, which covers every state apply including a
    /// recovery's own load, and `acceptEndedStateRecovery`, which covers the daemon's answer even when
    /// the recovery's follow-up load fails): in every case nothing remains for the banner to report, and
    /// no further stream frame can ever arrive to clear it on its own for an ended session. Also called
    /// from `beginStop()`, since a stopped viewer's next `start()` is a new lifecycle with no failure of
    /// its own to report and must begin the stage 2 backoff ladder fresh rather than resuming one left
    /// over from before the stop.
    private func clearConnectionOutage() {
        connectionGraceTask?.cancel()
        connectionGraceTask = nil
        inputTimeoutCorroborationProbeTask?.cancel()
        inputTimeoutCorroborationProbeTask = nil
        cancelUnreachableRedialTick()
        connectionStageTracker.frameReceived()
        syncConnectionStageObservables()
    }

    /// A reconnect attempt failed for a reason that does not by itself prove the device is unreachable
    /// (a slow link, a momentary drop): moves the tracker to `.reconnecting` and arms the grace timer
    /// if one is not already running. Called from both `handleDisconnect` (the stream broke) and
    /// `handleConnectError` (a reconnect attempt's own request failed), for every transient failure
    /// except `allCandidatesUnreachable`, which is stronger evidence and jumps straight past this to
    /// `registerUnreachableConnectionAttempt()`.
    private func registerTransientConnectionLoss() {
        connectionStageTracker.streamLost()
        syncConnectionStageObservables()
        armConnectionGraceTaskIfNeeded()
    }

    /// Arms the caller-owned grace timer `TerminalConnectionStageTracker.graceElapsed()` needs, unless
    /// one is already running. Idempotent by design: a losing streak that keeps calling
    /// `registerTransientConnectionLoss()` on every failed redial must not keep pushing the banner's
    /// appearance out; only the first failure in a streak starts the clock.
    private func armConnectionGraceTaskIfNeeded() {
        guard connectionGraceTask == nil else { return }
        let graceSeconds = connectionBannerGraceSeconds
        connectionGraceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(graceSeconds))
            guard let self, !Task.isCancelled else { return }
            self.connectionGraceTask = nil
            self.connectionStageTracker.graceElapsed()
            self.syncConnectionStageObservables()
        }
    }

    /// A reconnect attempt exhausted every known candidate address: hard evidence the device is
    /// actually unreachable, not merely a slow or momentarily dead link. Jumps straight to stage 2 with
    /// no grace period (see `TerminalConnectionStageTracker.enterUnreachable()`) and hands the redial
    /// cadence below the job of pacing every attempt from here on.
    ///
    /// Deliberately does not advance the backoff ladder: while stage 2 persists several attempts can be
    /// in flight at once, so a failing attempt is not a tick. `armUnreachableRedialTick()` is the only
    /// thing that spends a rung, which is what keeps the redial cadence the ladder's, rather than
    /// whatever pace the failures happen to arrive at.
    private func registerUnreachableConnectionAttempt() {
        connectionGraceTask?.cancel()
        connectionGraceTask = nil
        connectionStageTracker.enterUnreachable()
        syncConnectionStageObservables()
        armUnreachableRedialTick()
    }

    /// Arms the stage 2 redial cadence on the ladder's next rung, unless it is already armed.
    ///
    /// Stage 2 means every candidate address has already refused a dial, so an attempt still in flight
    /// when the rung elapses is not progress worth waiting for: it is a dial against an address that was
    /// down when it started, and the link may well have come back since. The tick therefore starts a
    /// fresh dial alongside it rather than superseding it, and whichever one delivers a frame first wins
    /// (`registerLiveStreamFrame`). Waiting for the stale attempt's own transport budget instead is what
    /// made a phone that regained its link take a fixed ten seconds to paint (#676).
    ///
    /// Idempotent, and the only place the ladder advances while stage 2 persists: a failing attempt
    /// re-enters `registerUnreachableConnectionAttempt()` and finds the tick already armed, so it can
    /// neither spend a rung nor push the pending redial further out.
    private func armUnreachableRedialTick() {
        guard connectionStage == .unreachable, !isStopping, !isEndedState, !isSessionUnavailable else { return }
        guard unreachableRedialTask == nil else { return }
        let delay = connectionStageTracker.nextRedialDelay()
        lastScheduledReconnectDelayForTesting = .seconds(delay)
        trace("arm_unreachable_redial delay_ms=\(Self.traceDurationMilliseconds(.seconds(delay)))")
        unreachableRedialTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.unreachableRedialTask = nil
            self.startConcurrentUnreachableRedial()
            self.armUnreachableRedialTick()
        }
    }

    private func cancelUnreachableRedialTick() {
        unreachableRedialTask?.cancel()
        unreachableRedialTask = nil
    }

    /// The stage 2 tick's redial: a fresh dial that leaves whatever is still in flight running, capped at
    /// `maximumConcurrentUnreachableAttempts` live attempts. The cap retires the oldest attempt, which is
    /// the one with the least chance left of answering and the one whose stream handle would otherwise
    /// never be cancelled (`SpacesDeviceAPIStreamHandle` has no deinit cancellation).
    private func startConcurrentUnreachableRedial() {
        // `isSessionUnavailable` is re-checked here as well as on the tick: `markSessionUnavailable` can
        // land between this tick's sleep ending and its redial, and a dial started then would reinstate
        // the very cadence that call just cancelled.
        guard !isStopping, !isEndedState, !isSessionUnavailable else { return }
        while connectAttempts.count >= Self.maximumConcurrentUnreachableAttempts, let oldest = connectAttempts.keys.min() {
            retireConnectAttempt(oldest)
        }
        beginConnectAttempt(after: .zero)
    }

    private static func isAllCandidatesUnreachableError(_ error: Error) -> Bool {
        if case SpacesDeviceAPIClientError.allCandidatesUnreachable = error { return true }
        return false
    }

    /// Called by the banner's Retry button (stage 2 only; the button does not exist otherwise).
    /// Resets the backoff ladder and redials immediately, mirroring
    /// `SpacesMobileAppModel.resetActiveConnectionEndpoint()`'s pattern but scoped to this viewer's own
    /// client/channel rather than the app-wide one (see `replaceCommandChannel()`).
    func retryConnection() {
        guard connectionStage == .unreachable else { return }
        trace("retry_connection")
        connectionStageTracker.retryRequested()
        syncConnectionStageObservables()
        // The pending tick is paced on the ladder Retry just reset, so it is cancelled rather than left
        // to fire; the redial below re-arms it from the first rung once the reset is actually in effect.
        cancelUnreachableRedialTick()
        // Every attempt still in flight is retired here, synchronously, before anything else: removing an
        // attempt from `connectAttempts` is what makes its callbacks stale (`isCurrentConnect` tests
        // membership), so a handle cancelled below cannot deliver an `onDisconnect(nil)` that reaches
        // `handleDisconnect`'s clean-close branch and, while already `.unreachable`, spends the very rung
        // `retryRequested()` just reset -- which would pace a failed Retry's next attempt at 2s instead of
        // the promised 1s. Cancelling the handles matters on its own too: an automatic redial can already
        // have installed a stream (stage 2 gates entering the stage, not `connect()` itself), and
        // `SpacesDeviceAPIStreamHandle` has no deinit cancellation, so without this every Retry tap would
        // leak another live connection.
        cancelAllConnectAttempts()
        replaceCommandChannel()
        // The reset and the redial must happen in that order inside one task: `resetEndpointResolution()`
        // is what clears the resolver's cached winner, and `scheduleReconnect` is what starts the redial
        // that reads it (`nextStreamHost()`). Firing them as two independent unstructured tasks let the
        // redial's `nextStreamHost()` run before the reset actually cleared the cache, so Retry could
        // silently redial the very address it was meant to move on from. Re-arming the tick trails the
        // redial for the same reason it exists at all: the cadence must keep running even if this dial
        // hangs, and arming it here rather than above keeps the first rung measured from the redial.
        Task { [weak self] in
            guard let self else { return }
            await self.bridgeClient.resetEndpointResolution()
            self.scheduleReconnect(after: .zero)
            self.armUnreachableRedialTick()
        }
    }

    /// An input send timed out (bare `requestTimedOut`) while the stage tracker still believes the
    /// connection is up. Unlike `streamStalled`/`allCandidatesUnreachable`, a bare request timeout is
    /// inconclusive on its own: it can just mean this one round trip on the command channel was slow,
    /// so before treating it as a lost connection, this pings the daemon on the exact host the live
    /// stream currently depends on (see `SpacesDeviceAPIStreamHandle.host`). At most one probe runs at a
    /// time: a second timed-out send while a probe is already in flight is a no-op, since the first
    /// probe's outcome already answers the question the second one would ask.
    ///
    /// - An answered probe (any response, including a rejection) leaves the stream alone: no banner.
    /// - A failed probe or a probe timeout tears the stream down and reconnects through the normal
    ///   stream-lost path, so the banner appears after the usual grace exactly as it would for any other
    ///   transient disconnect.
    /// - No pinned host means no live stream to corroborate for (the handle is cleared with the stream,
    ///   and Demo Mode never opens one), so the timeout stays what it already was: a swallowed transient
    ///   input error, with the stream's own watchdog left to decide.
    private func startInputTimeoutCorroborationProbe() {
        guard inputTimeoutCorroborationProbeTask == nil else { return }
        guard let host = streamConnectedHost else { return }
        // Captured up front so a late failure can be checked against the stream it was actually probing:
        // the ping is in flight for as long as `timeout`, during which the stream can already be replaced
        // (a disconnect the ping raced with reconnects on its own, delivering a fresh, healthy handle)
        // before this probe's answer comes back.
        let probedHandle = streamHandle
        let timeout = inputTimeoutCorroborationProbeTimeout
        inputTimeoutCorroborationProbeTask = Task { [weak self] in
            guard let self else { return }
            let failure = await self.bridgeClient.sendPinnedPing(host: host, timeout: timeout)
            guard !Task.isCancelled else { return }
            self.inputTimeoutCorroborationProbeTask = nil
            guard let failure else {
                self.trace("input_timeout_probe_answered")
                return
            }
            self.trace("input_timeout_probe_failed error=\(self.sanitizedTraceDetail(failure.localizedDescription))")
            // The stream this probe was started for may already have been replaced by a new, healthy
            // one (the old stream disconnected and reconnected while the ping was still in flight): a
            // late failure must not tear down a stream it was never actually asking about.
            guard self.streamHandle === probedHandle else {
                self.trace("input_timeout_probe_stale")
                return
            }
            // A synthetic `.streamStalled` rather than the probe's own failure: the probe's error (e.g. a
            // generic "could not reach" from `SpacesDeviceEndpointResolver.connect(host:timeout:queue:)`,
            // which does not preserve the original transport error) is not guaranteed to match
            // `isTransientReconnectError`'s recognized shapes, and misclassifying it there would wrongly
            // surface a red `errorMessage` instead of routing to the stage banner: `.streamStalled` is
            // unambiguous and already carries the same "link is not healthy" meaning this probe is
            // confirming.
            await self.tearDownStream(reportingLoss: SpacesDeviceAPIClientError.streamStalled)
        }
    }

    /// Cancels the live stream connection and routes through `handleDisconnect` exactly as if the
    /// stream's own `onDisconnect` had fired with `error`, so the banner's grace period and reconnect
    /// cadence behave identically regardless of what actually noticed the loss.
    private func tearDownStream(reportingLoss error: Error) async {
        // Addressed at the attempt whose stream this is, not at "the model's stream": in stage 2 several
        // attempts can be live and only this one is being torn down.
        //
        // A conclusive input failure that lands before a cold open installs its stream has no attempt to
        // address, so it is dropped here without escalating, and the stream's own initial-event timeout is
        // what reports the link instead. That is accepted rather than covered: the window is the few
        // milliseconds between `subscribe` returning and this generation being recorded, and a keystroke
        // cannot normally be sent before the pane is attached and interactive.
        guard let generation = streamAttemptGeneration, let attempt = connectAttempts[generation] else { return }
        attempt.handle?.cancel()
        await handleDisconnect(SpacesDeviceAPIStreamDisconnect(error: error), generation: generation)
    }

    /// Drops `generation` from the live set, so everything it still has in flight is stale on arrival
    /// (`isCurrentConnect` tests membership), and cancels the dial task still running it. Leaves the
    /// stream handle alone: this is for an attempt whose stream has already ended on its own, where
    /// there is nothing left to cancel.
    private func dropConnectAttempt(_ generation: UInt64) {
        guard let attempt = connectAttempts.removeValue(forKey: generation) else { return }
        attempt.task?.cancel()
        if streamAttemptGeneration == generation { streamAttemptGeneration = nil }
    }

    /// Drops `generation` and cancels the stream it opened. For an attempt being taken out of service
    /// while its stream may still be live: a loser of the stage 2 race, the oldest attempt when the
    /// concurrency cap is reached, or any teardown. `SpacesDeviceAPIStreamHandle` has no deinit
    /// cancellation, so an attempt dropped without this leaks its connection. Never routes through
    /// `handleDisconnect`, so retiring an attempt reports nothing and paces nothing.
    private func retireConnectAttempt(_ generation: UInt64) {
        let handle = connectAttempts[generation]?.handle
        dropConnectAttempt(generation)
        handle?.cancel()
    }

    private func cancelAllConnectAttempts() { for generation in Array(connectAttempts.keys) { retireConnectAttempt(generation) } }

    /// Starts a fresh attempt after `delay`, retiring everything currently in flight. This is the
    /// ordinary redial: outside stage 2 exactly one attempt runs at a time, so a new one supersedes
    /// whatever is still running. The stage 2 ladder tick uses `startConcurrentUnreachableRedial()`
    /// instead, which keeps the in-flight attempt and races it.
    private func scheduleReconnect(after delay: Duration) {
        guard !isStopping else { return }
        guard !isEndedState else { return }
        lastScheduledReconnectDelayForTesting = delay
        scheduledReconnectCountForTesting += 1
        cancelAllConnectAttempts()
        beginConnectAttempt(after: delay)
    }

    private func beginConnectAttempt(after delay: Duration) {
        reconnectAttemptGeneration &+= 1
        let generation = reconnectAttemptGeneration
        let lifecycle = viewerAttachmentLifecycle
        let clientID = remoteClient.id
        trace(
            "schedule_reconnect delay_ms=\(Self.traceDurationMilliseconds(delay)) silent=\(shouldReconnectSilently ? 1 : 0) live=\(connectAttempts.count + 1)"
        )
        let attempt = TerminalConnectAttempt(generation: generation)
        connectAttempts[generation] = attempt
        attempt.task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await self?.connect(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: generation)
        }
    }

    private func connect(lifecycle: UInt64, clientID: String, reconnectAttempt: UInt64) async {
        guard isCurrentConnect(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: reconnectAttempt) else { return }
        if isEndedState {
            await loadEndedState()
            return
        }

        guard let attempt = connectAttempts[reconnectAttempt] else { return }
        let reconnectSilently = shouldReconnectSilently
        // Anchors this attempt's timing events. They live on the attempt, not on the model: a losing
        // stage 2 dial must report its own numbers when it ends, not the winner's.
        attempt.beginUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        attempt.isSilent = reconnectSilently
        // An attach no snapshot ever confirmed does not survive a reconnect. The daemon publishes the
        // attachment on the stream, so an attach whose confirming broadcast never arrived is an attach
        // this client cannot show evidence of: if the outage that dropped the stream outlasted the lease,
        // the daemon has since expired the attachment, and carrying the optimistic fact across would make
        // this connect skip its attach and leave the fresh snapshot's missing row reading as no loss at
        // all, since there was no confirmed attachment to lose. Cleared here rather than at teardown so
        // the attach below is the same statement that acts on it, leaving no window where a dismissal
        // would think there is nothing to detach.
        if !hasSnapshotConfirmedAttachment {
            // The attach this connect makes is a viewer attach, like every attach this model sends, so
            // giving the unconfirmed attachment up gives up the ownership held through it. That is the
            // same thing an expiry does to an owner's attachment, so it is recorded the same way, as a
            // reclaim this connect's bootstrap settles: the session comes back only if nothing owns it by
            // then, and a device that took it over during the outage keeps it, with the user offered the
            // ordinary Take Over action. Handing the one-shot automatic takeover back instead would make
            // the bootstrap preempt that device, which only an open or an ordinary foreground return may
            // do. A takeover still sending (`isBusy`) counts as that ownership: this client is not the
            // owner yet, but the attach below queues behind that request on the one command channel they
            // share, so it lands as a demotion of the ownership the takeover is in the middle of winning.
            if isOwner || isBusy { noteExpiredAttachment(droppedMode: .owner) }
            hasAttachedToSession = false
            noteAttachmentDropped()
        }
        // Arms this connect's reattach check with what this client holds going into its subscribe: see
        // `TerminalReattachCheckAfterReconnect`'s doc comment for why the check is settled at the first
        // snapshot `applyReducedState` applies, not fixed here to whatever the bootstrap read below
        // answers. Read after the discard above and after the pre-subscribe attach it leads to, not
        // before: a connect that gives an unconfirmed attachment up has already performed this recovery
        // itself, and arming on the fact it just cleared would have the bootstrap read start a second one
        // behind it. A first connect arms nothing for the same reason. `submittedStateCount` is read here,
        // before this connect's own bootstrap read or subscribe submits anything, so it names the last
        // submission the connection being replaced could possibly own; see the field's own doc comment for
        // why that boundary, not `lifecycle`/`clientID`, is what catches a snapshot that connection
        // submitted just before disconnecting and that lands only after this arm.
        reattachCheckAfterReconnect =
            hasAttachedToSession
            ? TerminalReattachCheckAfterReconnect(
                wasOwner: isOwner, lifecycle: lifecycle, clientID: clientID, submissionBoundary: submittedStateCount) : nil
        trace("connect_begin silent=\(reconnectSilently ? 1 : 0) attach_before_subscribe=\(shouldAttachBeforeSubscribing ? 1 : 0)")
        connectionState = reconnectSilently ? .idle : .connecting
        do {
            if shouldAttachBeforeSubscribing {
                try await attachViewerForCurrentLifecycle()
                guard isCurrentConnect(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: reconnectAttempt) else { return }
                trace("connect_attach_success")
            }
            guard isCurrentConnect(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: reconnectAttempt) else { return }
            // Every connect bootstraps from a direct read, an owner's included, and that read asks for no
            // screen. Its job is this session's ownership and runtime metadata, ahead of the stream: who
            // owns the session, whether this client is attached, and whether the session has ended, which
            // is what settles the viewer's connecting state and routes an ended session to its own load.
            // The screen is the subscription's job. A subscriber's initial frame is self-contained
            // whenever the session exports a screen at all, and when it exports none the session arms its
            // next broadcast to carry a full one, so the baseline a subscriber paints from always comes
            // down the stream. Asking for it here as well would move the identical frame twice on every
            // open (#672). The response is ordered out-of-band, so one that lands behind the new
            // subscription's initial refuses instead of regressing what the stream already delivered.
            //
            // It is started here, before `subscribe`, and awaited after it: the read rides this viewer's
            // command channel while the stream does its own dial and TLS handshake, so the two costs
            // overlap instead of adding up, taking a round trip off every open, which on a high-latency
            // link is hundreds of milliseconds (#674). Neither depends on the other: what makes the
            // baseline safe is the read being ordered against the stream by the reducer, not the order
            // the two requests were issued in.
            //
            // It is a structured child (`async let`), not a detached task, because the read must end when
            // the attempt that asked for it ends. It is cancelled with the enclosing task whenever this
            // attempt is torn down (`beginStop`, `scheduleReconnect` and the stream-disconnect path all
            // cancel the attempt's task), and a path out of this `do` that never reaches the await below
            // (the subscribe throwing, this attempt being retired) cancels and awaits it as the scope
            // exits. What makes that load-bearing is the command channel: the read holds this viewer's
            // channel, which serves one request at a time, and a cancelled caller gives its turn up
            // immediately. An orphaned read would instead hold the channel for its full timeout, with the
            // dismissal detach (`detachForStop`, same channel) and the next attempt's own bootstrap read
            // queued behind it.
            async let bootstrapRead = readStateForConnectBootstrap(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: reconnectAttempt)
            // The attachment this client holds as this subscription is opened. Only an acknowledgement the
            // daemon had already applied by then can be settled by the initial export it builds for this
            // subscriber: an attach acknowledged afterwards is genuinely missing from an export that
            // predates it, so the first payload's silence about this client says nothing. The bootstrap
            // read started just above is exactly what re-attaches inside that window: its own loss
            // recovery runs on this connection while the subscription's initial export is still in flight,
            // and reading that export's silence as a loss sends a second attach and a second takeover
            // behind the recovery's own (#737), the second of which re-attaches as a viewer and hands the
            // session back ownerless.
            let attachAcknowledgementsBeforeSubscribe = attachAcknowledgementCount
            let handle = try await bridgeClient.subscribe(
                sessionID: session.id, clientID: clientID, initialEventTimeout: streamInitialEventTimeout(forAttempt: reconnectAttempt)
            ) { [weak self] payload in
                guard let self else { return }
                guard self.isCurrentConnect(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: reconnectAttempt) else { return }
                // Any frame at all on a live stream is proof the connection is up, regardless of what it
                // contains; settle the banner (and, in stage 2, the race) before doing anything with the
                // payload itself.
                let isFirstSubscriptionPayload = self.registerLiveStreamFrame(for: reconnectAttempt)
                // Hand off and return. This is the session's flush rate — up to a few hundred payloads a
                // second under a streaming agent — and everything expensive about a payload (decoding the
                // render update, applying it to the baseline, re-encoding the full frame) happens in the
                // pipeline, off this actor.
                submitLatestState(
                    payload, isOutOfBand: false,
                    attachAcknowledgementsWhenSubscribed: isFirstSubscriptionPayload ? attachAcknowledgementsBeforeSubscribe : nil)
            } onDisconnect: { [weak self] disconnect in
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentConnect(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: reconnectAttempt) else {
                        return
                    }
                    await self.handleDisconnect(disconnect, generation: reconnectAttempt)
                }
            }
            guard isCurrentConnect(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: reconnectAttempt) else {
                handle.cancel()
                return
            }
            attempt.handle = handle
            attempt.connectedHost = handle.host
            streamAttemptGeneration = reconnectAttempt
            if let elapsedMS = attempt.firstFrameElapsedMSAwaitingHost {
                attempt.firstFrameElapsedMSAwaitingHost = nil
                logPerformanceEvent(name: "stream_first_frame", elapsedMS: elapsedMS, attributes: ["host": handle.host ?? ""])
            }
            errorMessage = nil
            // `subscribe` returning is only proof the dial and TLS handshake completed; it is not proof
            // the connection is actually usable, so no `stream_connect_end` success event is logged here.
            // `stream_first_frame` (in `registerLiveStreamFrame`) is the proven-connected moment, since
            // it fires only once the daemon has actually sent data back over this connection.
            trace("connect_subscribe_success")
            // The bootstrap read started above, before the subscribe. Its outcome is handled here, exactly
            // where it was handled when the read was issued at this point.
            let refreshedState = await bootstrapRead
            guard isCurrentConnect(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: reconnectAttempt) else { return }
            // Dropped only once the attempt's own work is actually over, which is here and not at the
            // subscribe above: while the bootstrap read is still in flight this task is the attempt, and
            // `attempt.task` is the only handle to it. Every teardown (`beginStop`, `scheduleReconnect`,
            // `retryConnection`, the concurrency cap, the ended-state transition) cancels through that
            // handle, and clearing it early would leave the read running with nothing able to stop it. The
            // attempt itself stays in `connectAttempts`: its stream is live from here on, and membership
            // is what lets its frames through.
            attempt.task = nil
            // Only a non-owner settles `isConnecting` on a bootstrap that answered nothing: an owner
            // reconnects silently, so it never raised the flag in the first place.
            if refreshedState == nil, !isOwner, !isStopping { connectionState = .idle }
        } catch {
            guard isCurrentConnect(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: reconnectAttempt) else { return }
            // Cleared before retiring: `attempt.task` is the task running this very line, and
            // `retireConnectAttempt` cancels whatever it finds there. Retiring is what makes this dead
            // attempt's late callbacks stale, and it has to happen before `handleConnectError` schedules
            // anything, or the schedule's own teardown would find this attempt still listed.
            attempt.task = nil
            retireConnectAttempt(reconnectAttempt)
            connectionState = .idle
            trace("connect_failure error=\(sanitizedTraceDetail(error.localizedDescription))")
            await handleConnectError(error, attempt: attempt)
        }
    }

    /// The dial-to-first-payload budget this attempt's subscription gets. Two kinds of attempt take the
    /// short one. A redial made while the device is already reported unreachable: the ladder tick will
    /// start a fresh dial alongside it anyway, so a dead dial only needs to be gone before it costs a
    /// concurrency slot. And a foreground resume's redial: it dials the address the shell's own foreground
    /// refresh just proved, so a dial that produces nothing in four seconds is worth replacing rather than
    /// waiting out. Neither changes the other: the unreachable ladder still paces itself independently.
    private func streamInitialEventTimeout(forAttempt generation: UInt64) -> Duration {
        connectionStage == .unreachable || foregroundRedialAttemptGeneration == generation
            ? Self.unreachableRedialStreamInitialEventTimeout : Self.streamInitialEventTimeout
    }

    /// `connect`'s bootstrap read, as one call taking only sendable values. `async let` evaluates its
    /// right-hand side in the child task, which is not main-actor isolated, so the `isCurrent` closure is
    /// built here instead: it calls a main-actor method synchronously and can only be formed in a
    /// main-actor context.
    private func readStateForConnectBootstrap(lifecycle: UInt64, clientID: String, reconnectAttempt: UInt64) async
        -> GhosttyRemoteSessionStatePayload?
    {
        await refreshLatestState(
            timeout: connectionStage == .unreachable ? Self.unreachableRedialStateRequestTimeout : Self.stateRequestTimeout,
            ignoreTransientTimeout: true, includesRenderUpdate: false, reason: "connect_bootstrap", lifecycle: lifecycle, clientID: clientID,
            isCurrent: { self.isCurrentConnect(lifecycle: lifecycle, clientID: clientID, reconnectAttempt: reconnectAttempt) })
    }

    /// Whether `reconnectAttempt` is still one of this viewer's live connect attempts. Membership in
    /// `connectAttempts`, not equality against a single current generation: stage 2 runs two attempts at
    /// once and both are current until one of them delivers a frame. Retiring an attempt is therefore
    /// what makes everything it still has in flight stale on arrival.
    private func isCurrentConnect(lifecycle: UInt64, clientID: String, reconnectAttempt: UInt64) -> Bool {
        !isStopping && viewerAttachmentLifecycle == lifecycle && remoteClient.id == clientID && connectAttempts[reconnectAttempt] != nil
    }

    private func isCurrentStateRefresh(lifecycle: UInt64, clientID: String) -> Bool {
        !isStopping && viewerAttachmentLifecycle == lifecycle && remoteClient.id == clientID
    }

    private func isCurrentForegroundResume(lifecycle: UInt64, clientID: String, resumeCycle: UInt64) -> Bool {
        !isStopping && isSceneActive && viewerAttachmentLifecycle == lifecycle && remoteClient.id == clientID && foregroundResumeCycle == resumeCycle
            && isForegroundResumeEvaluationPending
    }

    /// The client record an attach sends: this client, stamped with the moment it asks.
    ///
    /// What the daemon does with that `connectedAt` depends on which daemon it is, and the identity rule
    /// works either way because it reads the value back off the acknowledgement rather than remembering
    /// what it sent. A headless daemon stores and publishes the record as sent, so this stamp becomes the
    /// attachment's identity; the macOS daemon grants the lease itself and replaces the field with its own
    /// attach stamp (`GhosttyEmbeddedSessionHost.clientForAttachLease`), because a client whose liveness
    /// the lease decides cannot be trusted to date its own attachment. Each daemon guards its own mint the
    /// way `mintAttachmentConnectedAt` guards this one, so an attachment is identifiable on either.
    private func attachingClient() -> TerminalClient {
        TerminalClient(id: remoteClient.id, kind: remoteClient.kind, identity: remoteClient.identity, connectedAt: mintAttachmentConnectedAt())
    }

    /// The `connectedAt` this attach carries: now, or one millisecond past the last value this model
    /// minted, whichever is later.
    ///
    /// On a daemon that stores the record as sent, this value is the attachment's identity, and a clock
    /// reading is not enough to be one. The attaches that matter come back to back -- a recovery's
    /// re-attach and the redial behind it are consecutive round trips on the one command channel this
    /// model holds -- so two of them land inside the same millisecond, and a device whose clock steps
    /// backwards can even mint the same value minutes apart. Either way the second attachment would be
    /// indistinguishable from the first, and a snapshot the daemon exported for the attachment that ended
    /// would arm the confirmation for the one that replaced it, leaving the expiry behind it to read as a
    /// fresh loss. Ordering each mint against the last one is what makes them tell apart; the stamp stays
    /// an ISO8601 timestamp of the same precision the daemon mints at, and every reader parses both that
    /// and the whole-second form (`GhosttyRemoteSessionStateTimestamp.date`), including the lease this
    /// value seeds on a daemon that keeps it.
    private func mintAttachmentConnectedAt() -> String {
        let minted = TerminalSessionTimestamp.fractionalString(from: Date())
        var stamp = minted
        if let last = lastMintedAttachmentConnectedAt, let lastDate = TerminalSessionTimestamp.date(from: last),
            let mintedDate = TerminalSessionTimestamp.date(from: minted), mintedDate <= lastDate
        {
            stamp = TerminalSessionTimestamp.fractionalString(from: lastDate.addingTimeInterval(0.001))
        }
        lastMintedAttachmentConnectedAt = stamp
        return stamp
    }

    /// Records which attachment this client now holds, from the acknowledgement of the attach that
    /// established it: the `connectedAt` the daemon reports for this client id. An acknowledgement that
    /// names no attachment for this client leaves this model having never seen the daemon name its
    /// attachment, so it goes back to judging a snapshot by client id alone, which is all such a model can
    /// do -- and the one thing the unresolved state must not do forever, since nothing else would ever
    /// resolve it.
    private func noteAttachmentAcknowledged(_ payload: GhosttyRemoteSessionStatePayload?) {
        attachAcknowledgementCount &+= 1
        guard let entry = payload?.attachmentSnapshot?.clients.first(where: { $0.id == remoteClient.id }) else {
            // The daemon acknowledged the attach, so this client holds an attachment; it just did not name
            // it, which its own `try?` load of the post-control state allows. That is not the same as never
            // having attached: reading it as `unattached` would make the pre-first-attach rule admit any
            // later snapshot naming this client id — including the backlog the daemon exported for the
            // attachment that just ended — and re-arm the confirmation for an attachment that is over.
            attachmentIdentity = .acknowledgedWithoutIdentity
            return
        }
        attachmentIdentity = .resolved(entry.connectedAt)
        armConfirmationFromUnjudgedCandidate(resolvedIdentity: entry.connectedAt)
    }

    /// Arms the attachment confirmation from a broadcast that arrived before this acknowledgement did.
    ///
    /// The daemon broadcasts a new attachment to every subscriber before it answers the attach that made
    /// it, so on a subscription that is already open the payload naming the replacement can reach this
    /// client while the identity it would be matched against is still the previous attachment's, or none
    /// at all. That payload is refused at the time — it cannot be told apart from the backlog of the
    /// attachment that just ended, which matches on the same client id — and the daemon never sends it
    /// again: on a quiet session nothing else names the attachment, so the confirmation would stay unarmed
    /// and the next expiry would be read as nothing at all. Retaining that row and matching it against the
    /// identity the acknowledgement resolves closes the gap without weakening the rule: it is admitted only
    /// when it names exactly the attachment the daemon just confirmed, the same test the pre-first-attach
    /// path applies to a broadcast stamped before its acknowledgement.
    private func armConfirmationFromUnjudgedCandidate(resolvedIdentity: String) {
        guard let candidate = unjudgedAttachmentCandidate else { return }
        // Spent either way: a row naming another attachment describes one this client no longer holds.
        unjudgedAttachmentCandidate = nil
        guard candidate.connectedAt == resolvedIdentity else { return }
        trace("attachment_confirmed_by_retained_broadcast owner=\(candidate.mode == .owner ? 1 : 0)")
        snapshotConfirmedAttachmentMode = candidate.mode
    }

    /// Records that the attachment this client held is gone, so nothing the daemon published for it may
    /// speak for the attachment that replaces it until the daemon names that one. Called wherever the model
    /// learns an attachment ended -- the stream reporting the loss, a heartbeat answered `notFound`, a
    /// session that is no longer running, and the redial that gives an unconfirmed attachment up.
    private func noteAttachmentDropped() {
        attachmentIdentity = attachmentIdentity.afterAttachmentDropped
        // The window this opens is about a different attachment than any retained row describes.
        unjudgedAttachmentCandidate = nil
    }

    /// Whether this payload's attachment snapshot is evidence about the attachment this client holds now.
    ///
    /// Only the stream's own payloads are. A direct `.state` read is ordered against what the pipeline has
    /// already reduced rather than against the stream, so its answer can land ahead of an older stream
    /// payload that is still applied after it; and a command's own answer is the daemon replying to this
    /// client, not the session telling every subscriber what it holds -- the takeover acknowledgement,
    /// which `takeOver` submits in band on purpose, is exactly that.
    ///
    /// Among stream payloads, one that names this client for a different attachment than the one it holds
    /// (a different `connectedAt`) is about an attachment that is over: the backlog the daemon exported
    /// before this attachment existed, which would otherwise arm the confirmation and let the expiry that
    /// follows it in that backlog read as a fresh loss. A payload that names this client at all is judged
    /// against that identity; one that names it not at all is evidence either way, since that is what a
    /// loss looks like, and the confirmation being armed is what decides whether it is one.
    ///
    /// While an attach is unresolved the daemon has not named the attachment this client is establishing,
    /// so no snapshot naming this client can be matched against it and none of them is evidence: the
    /// pre-expiry backlog is exactly what arrives in that window, and admitting it would re-arm the
    /// confirmation for an attachment the daemon has already dropped, leaving the expiry behind it to read
    /// as a second loss and send a second attach that gives the reclaimed ownership away. A snapshot that
    /// still carries the identity that went away is refused for the same reason once the replacement is
    /// resolved, so the window closes with the acknowledgement rather than reopening the question.
    private func isAttachmentEvidence(
        _ output: TerminalRemoteStateReductionOutput, payload: GhosttyRemoteSessionStatePayload, isCommandResponse: Bool
    ) -> Bool {
        guard !output.isOutOfBand, !isCommandResponse else { return false }
        guard let entry = payload.attachmentSnapshot?.clients.first(where: { $0.id == remoteClient.id }) else { return true }
        switch attachmentIdentity {
        case .unattached: return true
        case .unresolved: return false
        // An acknowledgement that named nothing is resolved by the read that follows it, not by the
        // stream: a subscription opened before this attach keeps delivering payloads that may predate it,
        // and every snapshot naming this client matches on the id alone, which every attachment this
        // client ever made shares. The window is one round trip wide, and silent.
        case .acknowledgedWithoutIdentity: return false
        case .resolved(let identity): return entry.connectedAt == identity
        }
    }

    /// Starts or joins this lifecycle's sole viewer attach. The operation captures the client and command
    /// channel that created it, so stopping or restarting cannot let its late completion mutate a newer
    /// lifecycle. Stop awaits a captured operation before detaching that same client and channel.
    private func attachViewerForCurrentLifecycle() async throws {
        guard !hasAttachedToSession else { return }
        let operation: ViewerAttachmentOperation
        if let existing = viewerAttachmentOperation {
            operation = existing
        } else {
            let lifecycle = viewerAttachmentLifecycle
            let client = attachingClient()
            let channel = commandChannel
            let appearance = AppAppearanceStorage.current.resolvedThemeAppearance
            let task = Task { [bridgeClient, sessionID = session.id] in
                try await bridgeClient.attach(sessionID: sessionID, client: client, mode: .viewer, appearance: appearance, commandChannel: channel)
            }
            operation = ViewerAttachmentOperation(
                lifecycle: lifecycle, clientID: client.id, commandChannel: channel, appearance: appearance, task: task)
            viewerAttachmentOperation = operation
        }

        let acknowledgement: GhosttyRemoteSessionStatePayload?
        do { acknowledgement = try await operation.task.value } catch {
            if viewerAttachmentOperation?.lifecycle == operation.lifecycle { viewerAttachmentOperation = nil }
            throw error
        }
        guard viewerAttachmentOperation?.lifecycle == operation.lifecycle else { return }
        viewerAttachmentOperation = nil
        guard viewerAttachmentLifecycle == operation.lifecycle, !isStopping, remoteClient.id == operation.clientID else { return }
        hasAttachedToSession = true
        noteAttachmentAcknowledged(acknowledgement)
        lastAppearanceSentToSession = operation.appearance
        noteOwnerReportedByAttachAcknowledgement(acknowledgement)
        // Decided on what the acknowledgement left behind rather than on whether one arrived at all: a
        // payload can carry the session and no attachment snapshot (the daemon answers that way when its
        // attachment cache cannot be reseeded), which names the attachment no better than no payload does.
        try await resolveAttachmentIdentityWithStateRead(operation: operation)
    }

    /// Records which client the daemon reported as this session's owner when it answered this client's own
    /// attach, or the read that named the attachment behind it.
    ///
    /// A re-attach sent to recover a dropped attachment is answered in a window another device can take the
    /// session in, and this answer is the newest thing the client has about that: the loss that started the
    /// recovery is what cleared the ownership the stream last published, so a reclaim settled on that
    /// reading alone would send its unconditional takeover straight through the device that owns the
    /// session now.
    ///
    /// Kept as a fact of its own rather than applied through the pipeline. The daemon broadcasts the
    /// post-attach snapshot before it loads the state it answers this control with, so that broadcast is
    /// stamped at or before this answer; applying the answer would raise the reduction's staleness floor
    /// above the broadcast and refuse the one payload that can confirm the attachment -- the answer itself
    /// never can, being the daemon replying to this client rather than the session addressing its
    /// subscribers -- leaving the client attached with nothing able to report the next expiry as a loss.
    ///
    /// An answer carrying no attachment snapshot at all says nothing about ownership (the daemon's
    /// attachment authority is unknown there), so it leaves what is known standing rather than clearing it.
    private func noteOwnerReportedByAttachAcknowledgement(_ payload: GhosttyRemoteSessionStatePayload?) {
        guard let snapshot = payload?.attachmentSnapshot else { return }
        ownerClientIDReportedByAttachAcknowledgement = snapshot.attachments.first { $0.mode == .owner && $0.detachedAt == nil }?.clientID
    }

    /// Names the attachment an acknowledgement left unnamed, with the one thing that can: a `.state` read
    /// on the same command channel.
    ///
    /// The daemon loads the post-control state with `try?`, so an acknowledgement can land carrying no
    /// session state at all, leaving this client holding an attachment it cannot recognize in any snapshot
    /// (`acknowledgedWithoutIdentity`). Nothing on the stream resolves that: a subscription opened before
    /// this attach keeps delivering payloads that may predate it, and matching on the client id alone is
    /// exactly what admits the backlog of the attachment that just ended. The read is the answer because
    /// it is ordered after the attach on the daemon -- the same command channel carries one round trip at a
    /// time -- and it carries the attachment snapshot that names this client's `connectedAt`.
    ///
    /// A read that throws leaves the identity unresolved, so the throw is passed to the caller, whose own
    /// failure path is the model's one redial: the bootstrap behind it attaches again, and that attach's
    /// acknowledgement is the ordinary one that names the attachment.
    private func resolveAttachmentIdentityWithStateRead(operation: ViewerAttachmentOperation) async throws {
        guard case .acknowledgedWithoutIdentity = attachmentIdentity else { return }
        trace("attach_ack_without_state")
        let state = try await fetchTerminalState(timeout: Self.stateRequestTimeout, includesRenderUpdate: false)
        guard viewerAttachmentLifecycle == operation.lifecycle, !isStopping, remoteClient.id == operation.clientID else { return }
        noteAttachmentAcknowledged(state)
        noteOwnerReportedByAttachAcknowledgement(state)
        guard case .resolved = attachmentIdentity else {
            // One read, and never a second: the answer came back without a row for this client, so the
            // daemon is reporting a session whose attachment authority it cannot give (no snapshot at all)
            // or one this client's row is already gone from, and asking again on the same channel can only
            // get the same answer. The attach itself landed, so this is not turned into a failure either:
            // a redial tears down the subscription the viewer is reading output over, and a daemon in this
            // state would answer the next attach the same way, which is a redial loop paced by the
            // reconnect backoff -- a worse outcome than the one this read exists to avoid. The identity
            // stays unnamed instead, which is silent about every snapshot that matches on the client id,
            // and the ordinary paths still recover: a subscription's first payload with no row for this
            // client is read as the loss it is, and any redial attaches again and is named by that
            // acknowledgement.
            //
            // Accepted, with one gap named: on a subscription that was already open before this attach (the
            // recovery's re-attach), later payloads are not first-subscription payloads, so a stale-client
            // expiry landing after an unnamed attach is not read as a loss here, and the viewer can sit
            // attached in its own belief but refused input until something redials it. Reaching that needs
            // the same daemon's database to fail the post-control state load AND then answer this naming
            // read without this client's row, two failed reads around an attach that itself committed,
            // which describes a broken daemon rather than a path the product takes. Against such a daemon a
            // redial loop paced by the reconnect backoff is the worse outcome, and the gap closes on its
            // own at the next open or redial of the pane, whose attach is named by its own acknowledgement.
            trace("attach_identity_unnamed_by_read")
            return
        }
        trace("attach_identity_resolved_by_read")
    }

    /// - Parameter includesRenderUpdate: Whether this read asks the daemon for the session's screen. Only
    ///   the connect bootstrap read passes false (the subscription started with it delivers the frame);
    ///   every other read is the thing that brings the screen, so the default is what they all take.
    @discardableResult private func refreshLatestState(
        timeout: Duration = .seconds(3), ignoreTransientTimeout: Bool = false, applyToLatestState: Bool = true, includesRenderUpdate: Bool = true,
        reason: String = "state_refresh", lifecycle: UInt64? = nil, clientID: String? = nil, isCurrent: (() -> Bool)? = nil
    ) async -> GhosttyRemoteSessionStatePayload? {
        guard
            case .accepted(let payload) = await refreshLatestStateOutcome(
                timeout: timeout, ignoreTransientTimeout: ignoreTransientTimeout, applyToLatestState: applyToLatestState,
                includesRenderUpdate: includesRenderUpdate, reason: reason, lifecycle: lifecycle, clientID: clientID, isCurrent: isCurrent)
        else { return nil }
        return payload
    }

    private func refreshLatestStateOutcome(
        timeout: Duration = .seconds(3), ignoreTransientTimeout: Bool = false, applyToLatestState: Bool = true, includesRenderUpdate: Bool = true,
        reason: String = "state_refresh", lifecycle: UInt64? = nil, clientID: String? = nil, isCurrent: (() -> Bool)? = nil
    ) async -> StateRefreshOutcome {
        let refreshLifecycle = lifecycle ?? viewerAttachmentLifecycle
        let refreshClientID = clientID ?? remoteClient.id
        let refreshIsCurrent = { self.isCurrentStateRefresh(lifecycle: refreshLifecycle, clientID: refreshClientID) && (isCurrent?() ?? true) }
        trace(
            "fetch_state_begin timeout_ms=\(Self.traceDurationMilliseconds(timeout)) ignore_transient_timeout=\(ignoreTransientTimeout ? 1 : 0) reason=\(reason)"
        )
        logPerformanceEvent(name: "explicit_state_refresh_begin", attributes: ["reason": reason])
        let startedAt = Date()
        let appliedGenerationBeforeFetch = appliedStateCount
        do {
            let fetchedState = try await fetchTerminalState(timeout: timeout, includesRenderUpdate: includesRenderUpdate)
            return await applyOutOfBandState(
                fetchedState, reason: reason, startedAt: startedAt, appliedGenerationBeforeFetch: appliedGenerationBeforeFetch,
                applyToLatestState: applyToLatestState, refreshLifecycle: refreshLifecycle, refreshIsCurrent: refreshIsCurrent)
        } catch {
            guard refreshIsCurrent() else {
                trace("fetch_state_stale_lifecycle_failure reason=\(reason)")
                return .unavailable
            }
            // A cancelled read is not a failure to report: the attempt that asked for it is over. A
            // subscribe that threw is handled by that attempt's own error path, and a superseded attempt
            // applies nowhere. (`isTransientReconnectError` classifies `CancellationError` as transient
            // for the same reason; this returns before the failure trace, the failure metric and the
            // error banner rather than only suppressing the banner.)
            if error is CancellationError || Task.isCancelled {
                trace("fetch_state_cancelled reason=\(reason)")
                return .unavailable
            }
            trace(
                "fetch_state_failure error=\(sanitizedTraceDetail(error.localizedDescription)) ignore_transient_timeout=\(ignoreTransientTimeout ? 1 : 0) reason=\(reason)"
            )
            logPerformanceEvent(
                name: "explicit_state_refresh_failure", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt), attributes: ["reason": reason])
            if ignoreTransientTimeout, Self.isTransientReconnectError(error) {
                errorMessage = nil
                return .unavailable
            }
            if handleAuthenticationFailure(error) { return .unavailable }
            if let unavailableMessage = unavailableMessage(for: error) {
                markSessionUnavailable(unavailableMessage)
                return .unavailable
            }
            errorMessage = error.localizedDescription
            return .unavailable
        }
    }

    /// The tail every explicit, out-of-band state read shares: report the read's completion, order the
    /// payload into the reduction pipeline beside the live subscription, and translate the reducer's
    /// verdict into the outcome the caller acts on.
    ///
    /// Two routes reach it with a payload the daemon answered a direct request with. A `.state` read is
    /// one; the foreground resume's heartbeat is the other, which carries the session's state on its own
    /// response so that resume costs a single round trip. Both were captured at request time and re-enter
    /// beside a stream that never stopped, so both are ordered the same way.
    ///
    /// - Parameters:
    ///   - startedAt: When the request that produced `fetchedState` was sent, so the reported elapsed time
    ///     covers the whole round trip whichever request carried it.
    ///   - appliedGenerationBeforeFetch: `appliedStateCount` as it stood before that request was sent,
    ///     which is how a refusal tells "the stream overtook this read" from "nothing else landed".
    private func applyOutOfBandState(
        _ fetchedState: GhosttyRemoteSessionStatePayload, reason: String, startedAt: Date, appliedGenerationBeforeFetch: UInt64,
        applyToLatestState: Bool, refreshLifecycle: UInt64, refreshIsCurrent: () -> Bool
    ) async -> StateRefreshOutcome {
        guard refreshIsCurrent() else {
            trace("fetch_state_stale_lifecycle reason=\(reason)")
            return .unavailable
        }
        trace(
            "fetch_state_success reason=\(fetchedState.reason) runtime=\(traceSize(columns: fetchedState.runtimeState?.columns, rows: fetchedState.runtimeState?.rows)) frame=\(traceSize(columns: fetchedState.renderSnapshot?.columns, rows: fetchedState.renderSnapshot?.rows)) owner=\(traceOwnerID(fetchedState.attachmentSnapshot))"
        )
        logPerformanceEvent(
            name: "explicit_state_refresh_end", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt), count: fetchedState.outputByteCount,
            attributes: ["reason": reason, "render_update": fetchedState.renderUpdate == nil ? "0" : "1"])
        // Same trade as the takeover apply: this await rides the reduction pipeline's strict FIFO
        // behind whatever the live subscription queued ahead of it — for the connect bootstrap fetch,
        // behind whatever the subscription flushed while the fetch was in flight — rather than jumping
        // the queue, because reduction is off-main, keeps up with a single subscription's rate, and
        // depends on seeing every payload in submission order to keep its delta baseline valid. Callers
        // hold their own transitional flag across the wait by design (`isConnecting` for the connect
        // bootstrap, `isBusy` for takeover confirmation), so the UI does not settle out of that state
        // until the fetched payload has actually landed.
        //
        // Out-of-band: every response that reaches here — the connect bootstrap, a resync, the ownership
        // handshake's owner-bootstrap read, the ended/stopped-state recovery refreshes, the foreground
        // resume's heartbeat — describes the session as it was when it was asked, re-entering beside a
        // subscription that never stopped. The reducer orders it against what it has already reduced, so
        // one that was overtaken by the stream refuses rather than regressing the screen or the metadata.
        if applyToLatestState {
            let output = await applyLatestState(fetchedState, isOutOfBand: true, lifecycle: refreshLifecycle)
            // A response the reducer refused whole judged its raw payload stale against a newer state
            // the stream has already delivered. Returning the raw payload is what let callers derive
            // state the apply itself refuses to derive — the ownership handshake seeding the owner
            // render epoch (and with it the epoch every input and resize request quotes) from a
            // superseded session generation, and the ended-state recovery reading a delayed exit
            // report from a run that has already been relaunched as this session being dead. The
            // ordinary wrapper therefore still answers nil. Foreground ownership is the sole caller
            // that can use the accepted stored payload, and only when a stream output actually landed
            // after this read started.
            if output.reduction?.isRefusedPayload == true {
                trace("fetch_state_refused reason=\(reason)")
                guard let storedPayload = output.reduction?.storedPayload, appliedStateCount > appliedGenerationBeforeFetch + 1 else {
                    return .unavailable
                }
                return .superseded(storedPayload)
            }
            // What a caller gets back is the reduction's own payload, not the response as it arrived:
            // it is the response as the reducer actually admitted it, its render update resolved to
            // the materialized frame where the frame applied and stripped where it did not. A partial
            // refusal is what makes that distinction load-bearing. A frame at or below the revision
            // this client already retains in the same owner epoch is refused on its own while the
            // payload's metadata is ordered separately and genuinely merges, so
            // `isRefusedPayload` stays false and the check above lets the response through —
            // with the refused frame still on it. Read from the raw response, that frame is what the
            // ownership handshake would seed the owner render epoch's bootstrap snapshot from; read
            // from the reduced payload there is no screen on it at all, and the handshake falls back
            // to `latestState`, which holds the newer frame the refusal was measured against.
            //
            // A nil reduction is no more readable than a refusal, so it answers the same way. The
            // pipeline reduces every payload it is handed except a `clipboard_write`, which carries an
            // event and no state — and no `.state` response is stamped with that reason (see
            // `applyLatestState`), so this is unreachable rather than a fallback. Returning the
            // unreduced response here would be the one way back to handing out a frame nothing
            // admitted.
            guard let reducedPayload = output.reduction?.payload else {
                trace("fetch_state_unreduced reason=\(reason)")
                return .unavailable
            }
            return .accepted(reducedPayload)
        }
        return .accepted(fetchedState)
    }

    private func fetchTerminalState(timeout: Duration, includesRenderUpdate: Bool) async throws -> GhosttyRemoteSessionStatePayload {
        try await bridgeClient.fetchState(
            sessionID: session.id, includesRenderUpdate: includesRenderUpdate, timeout: timeout, commandChannel: commandChannel)
    }

    /// What a connect-failure handler revalidates itself against after each of its suspension points.
    /// Captured by `handleDisconnect` and `handleConnectError` before their first `await`.
    ///
    /// Neither handler can revalidate by membership (`isCurrentConnect`): both run for an attempt that
    /// has deliberately already been taken out of `connectAttempts` (dropped by `handleDisconnect`,
    /// retired by `connect()`'s catch), which is exactly what makes the rest of that attempt's traffic
    /// stale. What they revalidate instead is the viewer itself and whether the connection has been
    /// proven up since.
    private struct ConnectFailureRevalidation {
        let lifecycle: UInt64
        let clientID: String
        let liveStreamFrameCount: UInt64
    }

    private var connectFailureRevalidation: ConnectFailureRevalidation {
        ConnectFailureRevalidation(lifecycle: viewerAttachmentLifecycle, clientID: remoteClient.id, liveStreamFrameCount: liveStreamFrameCount)
    }

    /// Whether the failure this handler is reporting has been overtaken while the handler was suspended.
    ///
    /// Both `handleDisconnect` and `handleConnectError` suspend across state reads (the ended-state and
    /// launch-not-ready recoveries), and in stage 2 a second dial is racing for the whole of that
    /// suspension: the frame that wins the race can land while this handler is parked, promoting that
    /// dial's stream, retiring everything else and clearing the outage. A handler that resumes after
    /// that point must schedule nothing, spend no ladder rung and move no stage -- above all it must not
    /// reach `scheduleReconnect`, which cancels every live attempt, the winner included, tearing down
    /// the very stream that just recovered the viewer.
    private func isConnectFailureOvertaken(_ revalidation: ConnectFailureRevalidation) -> Bool {
        isStopping || viewerAttachmentLifecycle != revalidation.lifecycle || remoteClient.id != revalidation.clientID
            || liveStreamFrameCount != revalidation.liveStreamFrameCount
    }

    /// One attempt's stream ended. `generation` names it: in stage 2 several attempts can be live at
    /// once, and everything below reads that attempt's own evidence (did it ever deliver a frame, what
    /// did its dial conclude), never the model's idea of "the stream".
    private func handleDisconnect(_ disconnect: SpacesDeviceAPIStreamDisconnect, generation: UInt64) async {
        guard let attempt = connectAttempts[generation] else { return }
        let revalidation = connectFailureRevalidation
        let dialExhaustedAllCandidates = disconnect.dialExhaustedAllCandidates
        let error = disconnect.error
        let reconnectSilently = shouldReconnectSilently
        trace("disconnect error=\(sanitizedTraceDetail(error?.localizedDescription ?? "nil")) silent=\(reconnectSilently ? 1 : 0)")
        logPerformanceEvent(
            name: "stream_disconnect",
            attributes: [
                "error": error.map { DevicePerformanceLog.sanitized($0.localizedDescription) } ?? "clean",
                "delivered_frame": attempt.deliveredFrame ? "1" : "0", "exhausted": dialExhaustedAllCandidates ? "1" : "0",
            ])
        // Captured before the stream state below is cleared: this is evidence about the stream that just
        // ended, not about whatever connect() installs next. `dialExhaustedAllCandidates` in particular
        // arrives as part of this disconnect event rather than being read off the attempt's handle or
        // re-queried from the resolver here: the backend that recorded the failed dial captures the
        // verdict at that moment and hands it along with the event (see `SpacesDeviceAPIStreamDisconnect`).
        // That matters for two independent reasons. First, timing: `connect()` starts the subscription
        // before it installs the returned handle onto the attempt, and both that installation and a
        // fast dial failure's disconnect callback are ordinary main-actor jobs, so a failure reported
        // before the handle lands would find no handle to read a verdict from. Second, staleness: the
        // resolver behind the verdict is shared per device across every pane's stream, so another pane's
        // own redial can land between this dial's failure and a later query and self-reset the resolver's
        // failed-host set, silently erasing real "every candidate is down" evidence a later query would
        // have missed.
        let deliveredFrame = attempt.deliveredFrame
        // Dropped, not retired: this attempt's stream has already ended, so there is no live connection
        // left to cancel, and cancelling one that ended on its own would be indistinguishable from this
        // viewer taking a live stream out of service.
        dropConnectAttempt(generation)
        // A probe still in flight was asking about the stream that just ended, not about whatever
        // `connect()` installs next: without cancelling it here, a probe started by stream A's input
        // timeout can outlive A, and while it is in flight `startInputTimeoutCorroborationProbe`'s
        // single-flight guard (`inputTimeoutCorroborationProbeTask != nil`) blocks a fresh probe for
        // stream B's own input timeout, and A's probe's `streamHandle === probedHandle` staleness check
        // then correctly no-ops on its answer, so B's timeout is never reconsidered at all.
        inputTimeoutCorroborationProbeTask?.cancel()
        inputTimeoutCorroborationProbeTask = nil
        connectionState = .idle
        if !reconnectSilently {
            takeoverAttemptState = TerminalViewerTakeoverAttemptState(isBusy: isBusy, isAwaitingTakeoverConfirmation: false)
            hasConfirmedOwnerInputReadiness = false
            isInputSurfaceReady = false
        }
        if isStopping { return }
        if isEndedState {
            connectionState = .idle
            takeoverAttemptState = .none
            errorMessage = nil
            if latestState?.renderSnapshot == nil, !hasRetriedEndedStateAfterStreamClose {
                hasRetriedEndedStateAfterStreamClose = true
                await loadEndedState()
            }
            return
        }
        if deferStreamLossToForegroundRedial(error) { return }
        if let error {
            let isTransient = Self.isTransientReconnectError(error)
            // Transient first: a stream the OS tore down while the app was suspended comes back dead and
            // reconnects immediately, so it must never be read as a revoked pairing and sent to the
            // re-pair screen. Only a failure that is not already known-retryable is offered to the
            // authentication classification.
            if !isTransient, handleAuthenticationFailure(error) { return }
            if await retryStartingStateIfLaunchIsNotReady(error, reason: "disconnect_starting_launch_not_ready") { return }
            if isConnectFailureOvertaken(revalidation) { return }
            if await recoverEndedStateIfLiveStreamIsMissing(error, reason: "disconnect_missing_live_stream") { return }
            if isConnectFailureOvertaken(revalidation) { return }
            if let unavailableMessage = unavailableMessage(for: error) {
                markSessionUnavailable(unavailableMessage)
                return
            }
            if isTransient, latestState != nil {
                errorMessage = nil
                // A stream dial failure never throws the command channel's racing
                // `allCandidatesUnreachable`: `openSessionStream` hands back a handle before the
                // `NWConnection` dials, so a failed dial always arrives here, through `onDisconnect`, not
                // through `handleConnectError`. Exhausting every candidate is therefore this path's own
                // stage 2 evidence, consulted the same way `handleConnectError` consults the thrown
                // error, but only when the stream that just ended never delivered a frame: the daemon
                // sends an initial state event on every successful subscribe, so a stream that dialed
                // successfully always delivers one promptly, and a live stream that later stalled or was
                // reset is stage 1 evidence only, not proof the redial itself failed to dial. `error`
                // itself is also consulted directly: `handleInputSendError` routes an input send that
                // failed with the command channel's own `allCandidatesUnreachable` through this same path
                // (see `tearDownStream(reportingLoss:)`), and that is conclusive regardless of the stream.
                // Once already `.unreachable`, every further failed attempt keeps pacing on the stage 2
                // ladder rather than dropping back to the fixed cadence below.
                let dialFailed = !deliveredFrame
                // Accepted: `deliveredFrame` cannot distinguish a dial that was refused outright from one
                // that completed the TLS handshake and then timed out waiting for the daemon's initial
                // state event, so this reads both the same way. "Device unreachable" with Retry is a fair
                // description of either (the daemon was not there to answer, whichever step it dropped
                // out at), and the banner clears the moment a frame actually arrives, so a misattributed
                // handshake-then-stall self-heals on the very next successful connect rather than sticking.
                let allCandidatesFailed = dialFailed && dialExhaustedAllCandidates
                if connectionStage == .unreachable || allCandidatesFailed || Self.isAllCandidatesUnreachableError(error) {
                    // The stage 2 redial cadence owns every attempt from here on, so nothing is scheduled
                    // for this failure alone: an attempt ending is not a tick, and a ladder rung is spent
                    // only by `armUnreachableRedialTick()`.
                    registerUnreachableConnectionAttempt()
                    return
                }
                registerTransientConnectionLoss()
            } else {
                errorMessage = error.localizedDescription
            }
        } else {
            // Once already unreachable, a clean close of a redial that delivered no frame is kept on
            // the stage 2 ladder the same way the `if let error` branch above keeps an error-carrying
            // disconnect on it: a frame would have returned the tracker to `.connected` first (see
            // `deliveredFrame` above), so this can only fire for a redial, never a stream
            // that was actually live. Without this, `registerTransientConnectionLoss()` below is a
            // no-op while already unreachable, and the redial drops back to the fixed 150ms/1s cadence.
            if connectionStage == .unreachable {
                registerUnreachableConnectionAttempt()
                return
            }
            // A clean close (e.g. the daemon restarting, or this viewer's own stream being cancelled and
            // replaced) is exactly as much evidence of a lost connection as a transient error is: without
            // this, a clean close falls straight through to `scheduleReconnect` untouched, so the banner
            // never shows during a daemon restart.
            registerTransientConnectionLoss()
        }
        scheduleReconnect(after: reconnectSilently ? Self.silentReconnectDelay : .seconds(1))
    }

    /// A connect attempt's own request failed (as opposed to its stream ending, which is
    /// `handleDisconnect`). `attempt` is the record that failed, already retired by the caller: it is
    /// passed rather than looked up so this reports the failing attempt's own timing and identity even
    /// when another attempt is still racing.
    private func handleConnectError(_ error: Error, attempt: TerminalConnectAttempt) async {
        let revalidation = connectFailureRevalidation
        trace("connect_error error=\(sanitizedTraceDetail(error.localizedDescription)) silent=\(shouldReconnectSilently ? 1 : 0)")
        logPerformanceEvent(
            name: "stream_connect_end", elapsedMS: DevicePerformanceLog.elapsedMS(sinceUptimeNanoseconds: attempt.beginUptimeNanoseconds),
            attributes: [
                "attempt": String(attempt.generation), "silent": attempt.isSilent ? "1" : "0", "success": "0",
                "error": DevicePerformanceLog.sanitized(error.localizedDescription),
            ])
        let isTransient = Self.isTransientReconnectError(error)
        // Transient first, for the same reason as `handleDisconnect`: a connect that failed on a network
        // still settling after a foreground resume is retried, not read as revocation.
        if !isTransient, handleAuthenticationFailure(error) { return }
        if await retryStartingStateIfLaunchIsNotReady(error, reason: "connect_starting_launch_not_ready") { return }
        if isConnectFailureOvertaken(revalidation) { return }
        if await recoverStartingStateAfterTerminalStopped(error, reason: "connect_starting_terminal_stopped") { return }
        if isConnectFailureOvertaken(revalidation) { return }
        if await recoverEndedStateIfLiveStreamIsMissing(error, reason: "connect_missing_live_stream") { return }
        if isConnectFailureOvertaken(revalidation) { return }
        if let unavailableMessage = unavailableMessage(for: error) {
            markSessionUnavailable(unavailableMessage)
            return
        }
        if isTransient, latestState != nil {
            errorMessage = nil
            // Exhausting every known candidate is stronger evidence than any other transient failure:
            // it jumps straight to stage 2 and reschedules on the backoff ladder instead of the fixed
            // cadence below, so this branch returns rather than falling through to it. Once already
            // `.unreachable`, every further failed attempt keeps pacing on the stage 2 ladder rather than
            // dropping back to the fixed cadence, even when this particular attempt's own failure is not
            // itself `allCandidatesUnreachable`.
            if Self.isAllCandidatesUnreachableError(error) || connectionStage == .unreachable {
                // See `handleDisconnect`'s matching branch: in stage 2 the redial cadence paces every
                // attempt, so a single failure schedules nothing and spends no rung.
                registerUnreachableConnectionAttempt()
                return
            }
            registerTransientConnectionLoss()
        } else {
            errorMessage = error.localizedDescription
        }
        scheduleReconnect(after: shouldReconnectSilently ? Self.silentReconnectDelay : .seconds(1))
    }

    private func recoverEndedStateIfLiveStreamIsMissing(_ error: Error, reason: String) async -> Bool {
        guard Self.isMissingLiveStateStreamError(error), !isStopping else { return false }
        let lifecycle = viewerAttachmentLifecycle
        let clientID = remoteClient.id
        trace("missing_live_stream_state_refresh reason=\(reason)")
        // A concurrent `takeOver()` may be suspended awaiting its own network response while this
        // recovery runs (see `TerminalViewerTakeoverAttemptState.confirmationPendingAfterRecoveryClearedBusy`'s
        // doc comment, which names this call site): `isAwaitingTakeoverConfirmation` is read here rather
        // than assumed, so a concurrent attempt's confirmation state is not clobbered by this recovery
        // clearing only `isBusy`.
        takeoverAttemptState = TerminalViewerTakeoverAttemptState(isBusy: false, isAwaitingTakeoverConfirmation: isAwaitingTakeoverConfirmation)
        connectionState = .connecting
        let refreshedState = await refreshLatestState(
            timeout: Self.stateRequestTimeout, ignoreTransientTimeout: true, reason: reason, lifecycle: lifecycle, clientID: clientID)
        guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return false }
        connectionState = .idle
        guard let refreshedState else { return false }
        if refreshedState.reasonKind == .terminated || Self.isEndedRuntimeState(refreshedState.runtimeState?.state) {
            acceptEndedStateRecovery()
            return true
        }
        return false
    }

    /// The device answered a recovery's state fetch with the session's final, already-ended state. Every
    /// recovery that lands here (`recoverEndedStateIfLiveStreamIsMissing`,
    /// `recoverEndedStateAfterTerminalStopped`) finishes the same way, and the outage must be cleared on
    /// each: no stream frame can ever arrive for an ended session, so `registerLiveStreamFrame()` would
    /// never otherwise clear a banner left showing from the outage the recovery just resolved.
    private func acceptEndedStateRecovery() {
        isSessionUnavailable = false
        // A fresh `takeOver()` may have started during the recovery's own await, passing its
        // `guard !isBusy` while `isBusy` read `false` (see
        // `TerminalViewerTakeoverAttemptState.sendingAfterRecoveryClearedConfirmation`'s doc comment,
        // which names both callers): `isBusy` is read here rather than assumed, so that new attempt's
        // busy state is not clobbered by this recovery clearing only its own confirmation.
        takeoverAttemptState = TerminalViewerTakeoverAttemptState(isBusy: isBusy, isAwaitingTakeoverConfirmation: false)
        errorMessage = nil
        clearConnectionOutage()
    }

    private func retryStartingStateIfLaunchIsNotReady(_ error: Error, reason: String) async -> Bool {
        guard Self.isStartingSessionLaunchNotReadyError(error), !isStopping, isStartingState else { return false }
        trace("starting_launch_not_ready_retry reason=\(reason)")
        // Same reachable race as `recoverEndedStateIfLiveStreamIsMissing`'s busy-clearing write above: see
        // `TerminalViewerTakeoverAttemptState.confirmationPendingAfterRecoveryClearedBusy`'s doc comment.
        takeoverAttemptState = TerminalViewerTakeoverAttemptState(isBusy: false, isAwaitingTakeoverConfirmation: isAwaitingTakeoverConfirmation)
        connectionState = .idle
        isSessionUnavailable = false
        errorMessage = nil
        scheduleReconnect(after: Self.silentReconnectDelay)
        return true
    }

    private func recoverStartingStateAfterTerminalStopped(_ error: Error, reason: String) async -> Bool {
        guard isStartingState else { return false }
        return await recoverEndedStateAfterTerminalStopped(error, reason: reason)
    }

    private func recoverEndedStateAfterTerminalStopped(_ error: Error, reason: String) async -> Bool {
        guard Self.isTerminalNoLongerLiveError(error), !isStopping else { return false }
        let lifecycle = viewerAttachmentLifecycle
        let clientID = remoteClient.id
        trace("terminal_stopped_state_refresh reason=\(reason)")
        // Same reachable race as `recoverEndedStateIfLiveStreamIsMissing`'s busy-clearing write above: see
        // `TerminalViewerTakeoverAttemptState.confirmationPendingAfterRecoveryClearedBusy`'s doc comment.
        // This method is also reachable from `routeInputSendRecovery`'s failed-input path, which the
        // enum's doc comment names as one of the three callers that can leave the race window open.
        takeoverAttemptState = TerminalViewerTakeoverAttemptState(isBusy: false, isAwaitingTakeoverConfirmation: isAwaitingTakeoverConfirmation)
        connectionState = .connecting
        let refreshedState = await refreshLatestState(
            timeout: Self.stateRequestTimeout, ignoreTransientTimeout: true, reason: reason, lifecycle: lifecycle, clientID: clientID)
        guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return false }
        connectionState = .idle
        guard let refreshedState else { return false }
        if refreshedState.reasonKind == .terminated || Self.isEndedRuntimeState(refreshedState.runtimeState?.state) {
            acceptEndedStateRecovery()
            return true
        }
        return false
    }

    private var shouldReconnectSilently: Bool {
        guard !isEndedState else { return false }
        return latestState != nil && (isWithinOwnerRecoveryGracePeriod || isAwaitingTakeoverConfirmation || isOwner)
    }

    private var isEndedState: Bool {
        let state = latestState?.runtimeState?.state ?? session.state
        return Self.isEndedRuntimeState(state)
    }

    /// Whether a lost-shell replacement for this failed session is pending or about to be asked for, set by
    /// the screen that owns the answer (`SpacesMobileAppModel.holdsFailedLostShellState`). Read inside
    /// `visibleText`, so a change to what it reads re-renders the screen.
    var holdsFailedStateForLostShellResume: () -> Bool = { false }

    private var isHoldingFailedState: Bool { (latestState?.runtimeState?.state ?? session.state) == .failed && holdsFailedStateForLostShellResume() }

    private var isStartingState: Bool { (latestState?.runtimeState?.state ?? session.state) == .starting }

    static func isEndedRuntimeState(_ state: TerminalSessionState?) -> Bool {
        guard let state else { return false }
        return state != .running && state != .starting
    }

    private var shouldRenderEndedTerminalSurface: Bool {
        // Demo terminals are never owned and never mutate, so they render their recorded frame through
        // the same read-only, locally-scrollable surface an ended session uses — regardless of whether
        // the recorded runtime state reads as running or exited.
        if isDemoMode { return latestState?.renderSnapshot != nil }
        guard isOwner == false, isEndedState else { return false }
        return latestState?.renderSnapshot != nil
    }

    private var activeOwnerDisplayLabel: String? {
        guard let ownerAttachment = activeOwnerAttachment else { return nil }
        return attachmentSnapshot.clients.first(where: { $0.id == ownerAttachment.clientID })?.identity.deviceName ?? attachmentSnapshot.clients
            .first(where: { $0.id == ownerAttachment.clientID })?.identity.hostName
            ?? attachmentSnapshot.clients.first(where: { $0.id == ownerAttachment.clientID })?.identity.label
    }

    /// A reclaim this cycle's own recovery left owed (`pendingExpiredAttachmentReclaim`) settles here
    /// instead of the ordinary attempt, under its own ownerless-only rule. The ordinary attempt is
    /// unchanged and may still preempt an active owner, which is what an iOS open and an ordinary
    /// foreground return do.
    private func finishForegroundStateEvaluation(resumeCycle: UInt64, acceptedState: GhosttyRemoteSessionStatePayload?) {
        guard foregroundResumeCycle == resumeCycle, isForegroundResumeEvaluationPending, isSceneActive else { return }
        // `isSceneActive` is guaranteed true by the guard above (nothing async runs between it and here).
        sceneState = .active(resume: .none)
        guard let acceptedState else {
            trace("foreground_resume_state_evaluation_finished_without_accepted_state cycle=\(resumeCycle)")
            // This cycle read nothing, so it decides nothing -- but a recovery it was in the middle of is
            // still owed its one ownership decision, and settlement stood down for the whole evaluation
            // precisely because this cycle owns that decision. Nothing else makes it on its own: a reclaim
            // is settled by a payload, and an ownerless terminal nobody is typing at produces none, so the
            // owner whose lease expired would sit as a viewer of a session nothing owns until the next
            // resume. Hand it to the model's one redial path, the same one the re-attach failure above
            // uses, whose connect bootstrap reads the state that settles it under the ownerless-only rule.
            if pendingExpiredAttachmentReclaim != nil, !isEndedState, !isSessionUnavailable, !isStopping {
                trace("foreground_resume_unsettled_reclaim_redial cycle=\(resumeCycle)")
                scheduleReconnect(after: shouldReconnectSilently ? Self.silentReconnectDelay : .seconds(1))
            }
            return
        }
        let fetchedRuntimeState = acceptedState.runtimeState?.state ?? session.state
        if fetchedRuntimeState == .starting {
            hasAttemptedAutomaticTakeover = false
            trace("foreground_resume_starting_state cycle=\(resumeCycle)")
            return
        }
        guard fetchedRuntimeState == .running else {
            hasAttemptedAutomaticTakeover = true
            trace("foreground_resume_nonrunning_state cycle=\(resumeCycle)")
            return
        }
        let fetchedOwnerClientID = acceptedState.attachmentSnapshot?.attachments.first(where: { $0.mode == .owner && $0.detachedAt == nil })?.clientID
        guard fetchedOwnerClientID != remoteClient.id else {
            hasAttemptedAutomaticTakeover = true
            trace("foreground_resume_owner_confirmed cycle=\(resumeCycle)")
            return
        }
        // A recovery this resume performed, or one a stream snapshot started while this evaluation was
        // still pending, owns this cycle's ownership decision: it is the same decision, and this cycle
        // makes exactly one.
        //
        // Settled against the owner this client has actually seen (`activeOwnerClientID`, the last applied
        // snapshot's), not the one this cycle's own response carried. The response is one payload, and
        // what it says about attachments can be less than what this client already knows: a stream payload
        // handing the session to another device can be applied in the same mailbox drain right behind it,
        // and an answer whose attachment snapshot is missing entirely (the daemon's attachment authority
        // unknown) names no owner at all. Reading "ownerless" out of either would take a live session away
        // from the device that owns it, which this rule exists to prevent. The ordinary attempt below is
        // deliberately left reading the response: preempting an active owner is what it is for.
        if recoveryOwnsTheOwnershipDecision(ownerClientID: activeOwnerClientID) {
            trace("foreground_resume_expired_attachment_reclaim cycle=\(resumeCycle)")
            return
        }
        trace("foreground_resume_rearm_auto_takeover cycle=\(resumeCycle) ownerless=\(fetchedOwnerClientID == nil ? 1 : 0)")
        beginAutomaticTakeover()
    }

    /// Whether an unfinished recovery, rather than the ordinary automatic takeover, owns this moment's
    /// ownership decision.
    ///
    /// The settle answers for a reclaim it can decide now. A reclaim it cannot decide yet owns the
    /// decision just as much: the settle stands down until this client holds an attachment again, since
    /// the daemon refuses a takeover from a client with no attachment row, and the re-attach that gets it
    /// there is asynchronous — so the very payload that reported the loss reaches the ordinary attempt
    /// with the intent recorded and nothing attached. An ordinary takeover sent in that window is the
    /// preemption the reclaim exists to prevent: refused outright for a detached client, or landing behind
    /// the re-attach and taking a live session from the device that owns it, against the rule that a
    /// lease-expired device comes back ownerless-only (`docs/spec.md`). Standing down costs nothing, since
    /// the one-shot is left unspent and the reclaim's own settle makes the decision the moment the
    /// re-attach lands; an open or an ordinary foreground return that lost no attachment never records an
    /// intent and so never reaches this branch.
    private func recoveryOwnsTheOwnershipDecision(ownerClientID: String?) -> Bool {
        if settleExpiredAttachmentReclaimIfPending(ownerClientID: ownerClientID) { return true }
        return pendingExpiredAttachmentReclaim != nil
    }

    /// Follows a reclaim's takeover to its outcome, so every path that settles one recovers the same way.
    ///
    /// A takeover that failed transiently never reached the daemon, which leaves the reclaim as unfinished
    /// as a re-attach that threw: the intent goes back and the retry is handed to `scheduleReconnect`, the
    /// model's one redial path. It drops the subscription, so nothing else can arrive before the redial,
    /// and the connect bootstrap's read is what settles the intent again, under the same ownerless-only
    /// rule and at the delay every other connect failure is paced by. The daemon's own answer is never
    /// retried: a refusal leaves the intent spent and its message on screen, and a session another client
    /// owns by now is left to that client, with the Take Over action for the user to decide.
    ///
    /// Started by the settle rather than awaited by its callers, because the three paths that settle a
    /// reclaim -- the snapshot-driven recovery, the foreground evaluation, and the connect bootstrap --
    /// are not all in a position to await a takeover, and a takeover whose retry depended on which of them
    /// asked for it would leave the other two ownerless on a timeout.
    private func retryReclaimTakeoverIfItFailedTransiently() {
        guard let takeover = automaticTakeoverTask else { return }
        let lifecycle = viewerAttachmentLifecycle
        let clientID = remoteClient.id
        Task { [weak self] in
            await takeover.value
            guard let self, self.isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID), self.didLastTakeoverFailTransiently else { return }
            guard !self.isEndedState, !self.isSessionUnavailable, !self.isStopping else { return }
            self.trace("expired_attachment_reclaim_takeover_retry")
            self.pendingExpiredAttachmentReclaim = .owner
            self.scheduleReconnect(after: self.shouldReconnectSilently ? Self.silentReconnectDelay : .seconds(1))
        }
    }

    /// Records the reclaim a dropped attachment leaves owed. The intent only ever rises: the second
    /// signal about one recovery knows less about the attachment that went away than the first did, since
    /// the confirmation and this client's ownership are both cleared by the time it arrives — a heartbeat
    /// answered `notFound` behind the snapshot that already reported the same expiry is exactly that — so
    /// an owner's reclaim is never lowered to a viewer's by what follows it.
    private func noteExpiredAttachment(droppedMode: TerminalAttachmentMode) {
        guard pendingExpiredAttachmentReclaim != .owner else { return }
        pendingExpiredAttachmentReclaim = droppedMode
    }

    /// Settles the reclaim a dropped attachment left owed, judged against the owner the state this
    /// decision is made on reports, and answers whether it settled anything so the ordinary attempt runs
    /// only when nothing was owed.
    ///
    /// The rule is the whole of `pendingExpiredAttachmentReclaim`'s meaning: take the session back only
    /// while nothing else owns it. It waits for this client to hold an attachment again, since the daemon
    /// refuses a takeover from a client with no attachment row — the re-attach the recovery owes, or the
    /// one a redial's connect bootstrap makes after a re-attach that failed.
    @discardableResult private func settleExpiredAttachmentReclaimIfPending(ownerClientID: String?) -> Bool {
        guard let droppedMode = pendingExpiredAttachmentReclaim else { return false }
        guard !isDemoMode, !isEndedState, !isSessionUnavailable, isSceneActive, !isStopping else { return false }
        // A pending foreground evaluation owns its cycle's one ownership decision and settles this same
        // intent itself, so nothing decides it out from under that evaluation here.
        guard !isForegroundResumeEvaluationPending else { return false }
        guard hasAttachedToSession else { return false }
        guard (latestState?.runtimeState?.state ?? session.state) == .running else { return false }
        // This client holds the session by the daemon's own answer to a takeover, and the stream has not
        // published that yet, so the answer can still be overtaken by this recovery's own attach: every
        // attach this model sends is a viewer attach, and one queued behind the takeover on the command
        // channel they share -- or sent by the redial that gave the attachment up in the first place --
        // demotes that ownership the moment it lands. Spending the reclaim on an ownership that is about to
        // be given away would leave the session ownerless with its one decision already made. The reclaim
        // stays owed instead, and the next payload settles it: the stream confirming this client's
        // attachment as the owner's satisfies it, and one reporting that it is not decides it under the
        // ordinary rule. The decision is still this recovery's in the meantime, which is what the answer
        // below says, so nothing else makes it.
        if isOwner, snapshotConfirmedAttachmentMode != .owner {
            trace("expired_attachment_reclaim_awaits_confirmed_ownership")
            return true
        }
        // The owner this decision is judged against is whichever of the two sources names one. The applied
        // snapshot is the session as this client has seen it; the answer to this client's own re-attach is
        // the daemon's own, from after the loss that started the recovery cleared the ownership the stream
        // had published, and it is the only place a device that took the session inside that round trip
        // appears. Either naming an owner is enough to stand down, which is what keeps the reclaim from
        // ever being the preemption only an open or an ordinary foreground return may make.
        let ownerToRespect = ownerClientID ?? ownerClientIDReportedByAttachAcknowledgement
        pendingExpiredAttachmentReclaim = nil
        ownerClientIDReportedByAttachAcknowledgement = nil
        // Spent whichever way this decision goes: the recovery has had its one ownership decision, and
        // leaving the one-shot armed would let the next payload turn it into the preemption only an open
        // or an ordinary foreground return is allowed to make.
        hasAttemptedAutomaticTakeover = true
        guard droppedMode == .owner, !isOwner, ownerToRespect == nil else {
            trace("expired_attachment_reclaim_stays_viewer owner=\(droppedMode == .owner ? 1 : 0) ownerless=\(ownerToRespect == nil ? 1 : 0)")
            return true
        }
        trace("expired_attachment_reclaim_takeover")
        beginAutomaticTakeover()
        retryReclaimTakeoverIfItFailedTransiently()
        return true
    }

    private func attemptAutomaticTakeoverIfNeeded() {
        // Demo Mode never takes over: the recorded frame renders read-only and the backend would reject
        // the attempt anyway.
        guard !isDemoMode else { return }
        guard !isEndedState else { return }
        guard isSceneActive else { return }
        guard !isForegroundResumeEvaluationPending else { return }
        // A recovery that has not settled ownership yet owns this decision, under its own rule.
        if recoveryOwnsTheOwnershipDecision(ownerClientID: activeOwnerClientID) {
            trace("auto_takeover_deferred_to_reclaim")
            return
        }
        guard !hasAttemptedAutomaticTakeover else { return }
        guard !isOwner else { return }
        guard !isSessionUnavailable else { return }
        let state = latestState?.runtimeState?.state ?? session.state
        guard state == .running else { return }
        beginAutomaticTakeover()
    }

    private func beginAutomaticTakeover() {
        guard !isStopping, isSceneActive else { return }
        cancelAutomaticTakeover()
        let context = AutomaticTakeoverContext(
            generation: automaticTakeoverGeneration, lifecycle: viewerAttachmentLifecycle, clientID: remoteClient.id)
        hasAttemptedAutomaticTakeover = true
        trace("auto_takeover_begin")
        automaticTakeoverTask = Task { [weak self] in
            guard let self, self.isCurrentAutomaticTakeover(context) else { return }
            await self.takeOver(automaticContext: context)
            if self.automaticTakeoverGeneration == context.generation { self.automaticTakeoverTask = nil }
        }
    }

    private func cancelAutomaticTakeover() {
        automaticTakeoverGeneration &+= 1
        guard let task = automaticTakeoverTask else { return }
        automaticTakeoverTask = nil
        task.cancel()
        takeoverAttemptState = .none
    }

    private func isCurrentAutomaticTakeover(_ context: AutomaticTakeoverContext) -> Bool {
        !Task.isCancelled && !isStopping && isSceneActive && automaticTakeoverGeneration == context.generation
            && viewerAttachmentLifecycle == context.lifecycle && remoteClient.id == context.clientID
    }

    private var isWithinOwnerRecoveryGracePeriod: Bool {
        guard let ownerRecoveryGraceDeadline else { return false }
        return ownerRecoveryGraceDeadline.timeIntervalSinceNow > 0
    }

    private func beginOwnerRecoveryGracePeriod(now: Date = Date()) {
        ownerRecoveryGraceDeadline = now.addingTimeInterval(Self.ownerRecoveryGraceInterval)
    }

    private func scheduleOwnershipSynchronization() {
        guard !isEndedState else { return }
        guard isOwner else { return }
        guard !isBusy else { return }
        if isSynchronizingOwnership {
            needsOwnershipSynchronizationAfterCurrentRun = true
            trace("ownership_sync_reschedule_after_current")
            return
        }
        trace(
            "schedule_ownership_sync viewport=\(traceSize(columns: viewportSize?.columns, rows: viewportSize?.rows)) runtime=\(traceSize(columns: latestState?.runtimeState?.columns, rows: latestState?.runtimeState?.rows))"
        )
        startOwnershipSynchronization()
    }

    private func startOwnershipSynchronization() {
        guard isOwner else { return }
        // `isSynchronizingOwnership` is guaranteed false here: `scheduleOwnershipSynchronization` only
        // calls this when it is not already true.
        ownershipSyncState = .scheduled
        ownershipSynchronizationTask?.cancel()
        ownershipSynchronizationTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: Self.ownershipSyncDebounce)
            guard !Task.isCancelled else { return }
            await self.runOwnershipSynchronization()
        }
    }

    /// How a `synchronizeOwnershipState` run concluded, which is what tells `runOwnershipSynchronization`'s
    /// defer whether releasing the open-screen hold is safe.
    ///
    /// - `noViewportTarget`: `awaitViewportSizeIfNeeded()` returned nil, so the run had no grid to test
    ///   against and issued no resize. The surface's report, the sync it triggers, and the frame that
    ///   would match it are all still coming; releasing here paints whatever stale grid the daemon last
    ///   reported instead.
    /// - `resizedAwaitingFrame`: the resize succeeded (`ownership_resize_success`) but
    ///   `awaitOwnerStateFromStream`'s bounded wait returned nil before the resized frame reduced. That
    ///   frame is en route; releasing paints the stale content it would have replaced.
    /// - `settled`: nothing further is coming from this run, so it is safe to ask the hold whether a
    ///   matching frame ever reduced. Covers a failed or skipped resize, a stream wait that did find a
    ///   fresh state, and every early return (lifecycle mismatch, ended-state recovery, an authentication
    ///   failure) — none of those leave a frame in flight either.
    private enum OwnershipSynchronizationOutcome {
        case noViewportTarget
        case resizedAwaitingFrame
        case settled
    }

    private func runOwnershipSynchronization() async {
        var shouldScheduleFollowUp = false
        var outcome = OwnershipSynchronizationOutcome.settled
        defer {
            // Releasing only makes sense when this run had a grid to test and confirmed nothing else is
            // going to produce a frame for it: `.noViewportTarget` never had one to test, and
            // `.resizedAwaitingFrame` has one en route from the resize this run just sent. Only `.settled`
            // asks the hold whether a matching frame ever reduced — and `releaseIfNoMatchingFrameArrived`
            // is already a no-op once one has, so calling it here for an already-satisfied or
            // already-released hold costs nothing. Once it does release, nothing else is going to produce
            // the frame the hold waited for, so the run that follows bootstraps the screen the ordinary
            // way rather than leaving the viewer preparing until the bounded wait expires.
            if case .settled = outcome, !shouldScheduleFollowUp, releaseOpenScreenHoldIfTheHandshakeProducedNoFrame(), ownerRenderEpochState == nil {
                shouldScheduleFollowUp = true
            }
            ownershipSynchronizationTask = nil
            ownershipSyncState = .idle
            if shouldScheduleFollowUp {
                needsOwnershipSynchronizationAfterCurrentRun = false
                scheduleOwnershipSynchronization()
            }
        }
        guard isOwner else { return }
        ownershipSyncState = .running
        errorMessage = nil
        let targetViewportSize = await awaitViewportSizeIfNeeded()
        logPerformanceEvent(
            name: "resize_reconciliation_begin",
            attributes: [
                "viewport_columns": String(targetViewportSize?.columns ?? 0), "viewport_rows": String(targetViewportSize?.rows ?? 0),
                "runtime_columns": String(latestState?.runtimeState?.columns ?? 0), "runtime_rows": String(latestState?.runtimeState?.rows ?? 0),
            ])
        let startedAt = Date()
        trace(
            "ownership_sync_begin viewport=\(traceSize(columns: targetViewportSize?.columns, rows: targetViewportSize?.rows)) runtime_before=\(traceSize(columns: latestState?.runtimeState?.columns, rows: latestState?.runtimeState?.rows))"
        )
        outcome = await synchronizeOwnershipState(targetViewportSize: targetViewportSize)
        logPerformanceEvent(
            name: "resize_reconciliation_end", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt),
            attributes: [
                "viewport_columns": String(targetViewportSize?.columns ?? 0), "viewport_rows": String(targetViewportSize?.rows ?? 0),
                "runtime_columns": String(latestState?.runtimeState?.columns ?? 0), "runtime_rows": String(latestState?.runtimeState?.rows ?? 0),
            ])
        trace(
            "ownership_sync_end runtime_after=\(traceSize(columns: latestState?.runtimeState?.columns, rows: latestState?.runtimeState?.rows)) owner=\(isOwner ? 1 : 0)"
        )
        shouldScheduleFollowUp = shouldResynchronizeOwnership(afterTargeting: targetViewportSize)
    }

    private func shouldResynchronizeOwnership(afterTargeting targetViewportSize: (columns: Int, rows: Int)?) -> Bool {
        guard isOwner, !isBusy else { return false }
        if needsOwnershipSynchronizationAfterCurrentRun { return true }
        guard let targetViewportSize, let viewportSize else { return false }
        return targetViewportSize.columns != viewportSize.columns || targetViewportSize.rows != viewportSize.rows
    }

    private func awaitViewportSizeIfNeeded() async -> (columns: Int, rows: Int)? {
        if let viewportSize { return viewportSize }
        for _ in 0..<Self.viewportSyncWaitIterations {
            try? await Task.sleep(for: Self.viewportSyncWaitStep)
            guard isOwner else { return nil }
            if let viewportSize { return viewportSize }
        }
        return viewportSize
    }

    private func synchronizeOwnershipState(targetViewportSize: (columns: Int, rows: Int)?) async -> OwnershipSynchronizationOutcome {
        let lifecycle = viewerAttachmentLifecycle
        let clientID = remoteClient.id
        guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return .settled }
        let previousEmittedAt = latestState?.emittedAt
        let previousScreenRevision = latestState?.screenStateRevision
        let previousRuntimeSize = latestState.map { ($0.runtimeState?.columns, $0.runtimeState?.rows) }
        let stateWaitTargetViewportSize: (columns: Int, rows: Int)?
        // Nil until this run has a grid to test against, which is the run's default outcome: nothing
        // resized, so nothing in flight from this run either.
        var outcome: OwnershipSynchronizationOutcome = targetViewportSize == nil ? .noViewportTarget : .settled
        if let targetViewportSize {
            if shouldResizeOwnerRuntime(to: targetViewportSize) {
                trace("ownership_resize_begin columns=\(targetViewportSize.columns) rows=\(targetViewportSize.rows)")
                stateWaitTargetViewportSize = targetViewportSize
                do {
                    lastSentResizeSize = targetViewportSize
                    resizeSerial &+= 1
                    let currentResizeSerial = resizeSerial
                    try await bridgeClient.resize(
                        context: TerminalCommandContext(sessionID: session.id, clientID: clientID, ownerEpoch: currentOwnerEpoch),
                        columns: targetViewportSize.columns, rows: targetViewportSize.rows, resizeSerial: currentResizeSerial,
                        timeout: Self.inputRequestTimeout, commandChannel: commandChannel)
                    trace("ownership_resize_success columns=\(targetViewportSize.columns) rows=\(targetViewportSize.rows)")
                    // Provisional: a matching frame reducing before the stream wait ends downgrades this
                    // to `.settled` below. Left as `.resizedAwaitingFrame` it means the wait is what times
                    // out, and that frame is still en route.
                    outcome = .resizedAwaitingFrame
                } catch {
                    trace(
                        "ownership_resize_failure columns=\(targetViewportSize.columns) rows=\(targetViewportSize.rows) error=\(sanitizedTraceDetail(error.localizedDescription))"
                    )
                    if await recoverEndedStateAfterTerminalStopped(error, reason: "ownership_resize_terminal_stopped") { return .settled }
                    if !isStopping, !Self.isTransientReconnectError(error) {
                        if handleAuthenticationFailure(error) { return .settled }
                        errorMessage = error.localizedDescription
                    }
                }
                guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return .settled }
            } else {
                lastSentResizeSize = targetViewportSize
                stateWaitTargetViewportSize = nil
                trace("ownership_resize_skip_matching_runtime columns=\(targetViewportSize.columns) rows=\(targetViewportSize.rows)")
            }
        } else {
            stateWaitTargetViewportSize = nil
        }
        let streamedState = await awaitOwnerStateFromStream(
            targetViewportSize: stateWaitTargetViewportSize, previousEmittedAt: previousEmittedAt, previousScreenRevision: previousScreenRevision,
            previousRuntimeSize: previousRuntimeSize)
        // The provisional `.resizedAwaitingFrame` only holds if the wait is what timed out; a matching
        // state found within it means the resize is no longer the reason nothing further is coming.
        // `.noViewportTarget` is untouched by this: `stateWaitTargetViewportSize` is nil in that case, so
        // `streamedState` is just whatever was already cached, not a resolution of the run's grid.
        if case .resizedAwaitingFrame = outcome, streamedState != nil { outcome = .settled }
        guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID), isOwner else { return .settled }
        // While the open hold is on, the first paint belongs to the hold's release and not to this
        // bootstrap: the grid this run targeted may already have been superseded by a newer report, and
        // painting it here would put that superseded screen up exactly as if there were no hold.
        if ownerRenderEpochState == nil, !openScreenHold.isHolding {
            if streamedState != nil {
                trace("ownership_sync_using_streamed_state")
                beginOwnerRenderEpoch(from: streamedState)
                return outcome
            }
            if hasUsableOwnerBootstrapState(latestState, targetViewportSize: targetViewportSize) {
                trace("ownership_sync_using_existing_state")
                beginOwnerRenderEpoch(from: latestState)
                return outcome
            }
            let refreshedState = await refreshLatestState(
                timeout: Self.stateRequestTimeout, ignoreTransientTimeout: true, reason: "owner_bootstrap_refresh", lifecycle: lifecycle,
                clientID: clientID)
            guard isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return .settled }
            trace(
                "ownership_sync_using_fetched_state render_update=\(refreshedState?.renderUpdate == nil ? 0 : 1) output_bytes=\(refreshedState?.outputByteCount ?? 0)"
            )
            let fallbackState: GhosttyRemoteSessionStatePayload? =
                if hasUsableOwnerBootstrapState(refreshedState, targetViewportSize: targetViewportSize) {
                    refreshedState
                } else if hasUsableOwnerBootstrapState(latestState, targetViewportSize: targetViewportSize) { latestState } else { nil }
            beginOwnerRenderEpoch(from: fallbackState)
        }
        return outcome
    }

    private func shouldResizeOwnerRuntime(to targetViewportSize: (columns: Int, rows: Int)) -> Bool {
        guard ownerRenderEpochState != nil else { return true }
        let runtimeColumns = latestState?.runtimeState?.columns
        let runtimeRows = latestState?.runtimeState?.rows
        return runtimeColumns != targetViewportSize.columns || runtimeRows != targetViewportSize.rows
    }

    private func awaitOwnerStateFromStream(
        targetViewportSize: (columns: Int, rows: Int)?, previousEmittedAt: String?, previousScreenRevision: UInt64?,
        previousRuntimeSize: (Int?, Int?)?
    ) async -> GhosttyRemoteSessionStatePayload? {
        guard targetViewportSize != nil else { return latestState }
        for _ in 0..<Self.postResizeStateSettleIterations {
            guard isOwner else { return nil }
            if let latestState,
                ownerStateLooksFresh(
                    latestState, targetViewportSize: targetViewportSize, previousEmittedAt: previousEmittedAt,
                    previousScreenRevision: previousScreenRevision, previousRuntimeSize: previousRuntimeSize)
            {
                return latestState
            }
            try? await Task.sleep(for: Self.postResizeStateSettleStep)
        }
        return nil
    }

    private func ownerStateLooksFresh(
        _ payload: GhosttyRemoteSessionStatePayload, targetViewportSize: (columns: Int, rows: Int)?, previousEmittedAt: String?,
        previousScreenRevision: UInt64?, previousRuntimeSize: (Int?, Int?)?
    ) -> Bool {
        guard hasUsableOwnerBootstrapState(payload, targetViewportSize: targetViewportSize) else { return false }
        if let targetViewportSize {
            let runtimeColumns = payload.runtimeState?.columns
            let runtimeRows = payload.runtimeState?.rows
            let matchesTargetViewport = runtimeColumns == targetViewportSize.columns && runtimeRows == targetViewportSize.rows
            let runtimeChanged = runtimeColumns != previousRuntimeSize?.0 || runtimeRows != previousRuntimeSize?.1
            let emittedChanged = payload.emittedAt != previousEmittedAt
            let screenRevisionChanged = payload.screenStateRevision != previousScreenRevision
            return matchesTargetViewport && (runtimeChanged || emittedChanged || screenRevisionChanged)
        }
        return payload.emittedAt != previousEmittedAt || payload.screenStateRevision != previousScreenRevision
    }

    private func hasUsableOwnerBootstrapState(_ payload: GhosttyRemoteSessionStatePayload?, targetViewportSize: (columns: Int, rows: Int)? = nil)
        -> Bool
    {
        TerminalRemoteSessionStatePolicy.hasUsableOwnerBootstrapState(
            payload, viewportColumns: targetViewportSize?.columns, viewportRows: targetViewportSize?.rows)
    }

    private func unavailableMessage(for error: Error) -> String? {
        guard Self.isTerminalSessionUnavailableError(error) else { return nil }
        return "This terminal session ended. Return to Terminals to open the current live session."
    }

    /// The daemon answered that this terminal no longer exists: show the unavailable message and stop
    /// every reconnect this viewer has running.
    ///
    /// Redialing cannot bring back a session the daemon has removed, so the tick and every live attempt
    /// go with the verdict. The tick matters most: it is armed independently of any one attempt's
    /// outcome (`armUnreachableRedialTick`), so a device that comes back after its terminal was removed
    /// would otherwise keep opening subscriptions on the ladder forever, behind an unavailable UI that
    /// can never change. Retiring the attempts closes the streams a stage 2 race may already have
    /// installed, which nothing else would cancel (`SpacesDeviceAPIStreamHandle` has no deinit
    /// cancellation). `scheduleReconnect`/`beginConnectAttempt` are deliberately left unguarded: every
    /// caller that reaches them past this point either resets `isSessionUnavailable` first (`start()`,
    /// `retryStartingStateIfLaunchIsNotReady`) or is the user's own explicit Retry.
    private func markSessionUnavailable(_ message: String) {
        isSessionUnavailable = true
        errorMessage = message
        cancelUnreachableRedialTick()
        cancelAllConnectAttempts()
    }

    private static func isTerminalSessionUnavailableError(_ error: Error) -> Bool {
        switch error {
        // Kept on the message: the daemon's `.sessionNotAvailable` code is coarser than this iOS
        // distinction — it also covers a still-starting session with no live state stream yet — so
        // branching on it would show "session ended" for a session that is merely not ready.
        // `.streamRejected` carries the same decoded-daemon-message shape as `.streamFailed`
        // (see `SpacesDeviceAPIClientError.isStreamHostTransportFailure`), so it is matched here
        // alongside it.
        case SpacesDeviceAPIClientError.requestFailed(let message, _), SpacesDeviceAPIClientError.streamFailed(let message, _),
            SpacesDeviceAPIClientError.streamRejected(let message, _):
            return message.localizedStandardContains("terminal session") && message.localizedStandardContains("is not available")
        default: return false
        }
    }

    private func handleAuthenticationFailure(_ error: Error) -> Bool {
        guard let recoveryMessage = SpacesDeviceAPIAuthentication.recoveryMessage(for: error) else { return false }
        cancelAutomaticTakeover()
        // `hasSentStopDetach` carries forward whatever it already reads (unlike `beginStop()`): this
        // tears the viewer down without going through `beginStop()`'s detach bookkeeping, which is
        // exactly the `.stopped(detachSent: false)` case documented on `TerminalViewerRunState`.
        runState = .stopped(detachSent: hasSentStopDetach)
        // `isBusy` is not touched here, so if a `takeOver()` is in flight this derives
        // `.sendingAfterRecoveryClearedConfirmation` rather than assuming the attempt is settled.
        takeoverAttemptState = TerminalViewerTakeoverAttemptState(isBusy: isBusy, isAwaitingTakeoverConfirmation: false)
        cancelAllConnectAttempts()
        endedStateTask?.cancel()
        endedStateTask = nil
        cancelUnreachableRedialTick()
        bufferedInputFlushTask?.cancel()
        bufferedInputFlushTask = nil
        cancelQueuedInputSends()
        ownershipSynchronizationTask?.cancel()
        ownershipSynchronizationTask = nil
        cancelTrailingRenderUpdateResync()
        bufferedInputText = ""
        hasAttachedToSession = false
        snapshotConfirmedAttachmentMode = nil
        attachmentIdentity = .unattached
        unjudgedAttachmentCandidate = nil
        ownerClientIDReportedByAttachAcknowledgement = nil
        pendingExpiredAttachmentReclaim = nil
        // This tears the viewer down without bumping `viewerAttachmentLifecycle` (see the comment on
        // `runState` above), so a stale check's lifecycle comparison alone would not catch it: cleared
        // here so no armed check outlives this run.
        reattachCheckAfterReconnect = nil
        hasConfirmedOwnerInputReadiness = false
        isInputSurfaceReady = false
        reportedOwnerReadyEpochID = nil
        needsOwnershipSynchronizationAfterCurrentRun = false
        invalidateLinkPreviewRequests()
        isPreparingLinkPreview = false
        linkPreviewErrorMessage = nil
        linkPreview = nil
        safariLink = nil
        linkNotice = nil
        ownershipSyncState = .idle
        errorMessage = nil
        onAuthenticationRequired(recoveryMessage)
        return true
    }

    /// The POSIX shapes a lost route surfaces on an established connection (the Wi-Fi radio going
    /// down, a tailnet route withdrawn, the device's own interface gone): the same codes
    /// `SpacesDeviceAPIClientError.isStreamHostTransportFailure` and Mac's
    /// `SpacesDeviceClient.isDeviceAPITransportFailure` treat as transport failure, so every classifier
    /// below reads them the same way rather than letting one of them fall through to `errorMessage`.
    private static func isRouteLossPOSIXCode(_ code: Int) -> Bool {
        code == Int(EHOSTDOWN) || code == Int(EHOSTUNREACH) || code == Int(ENETDOWN) || code == Int(ENETUNREACH)
    }

    /// Mirrors `SpacesDeviceAPIClientError.isStreamHostTransportFailure`'s `.dns`/`.tls` case: a name
    /// that does not resolve, or a handshake the path broke, is link evidence exactly like a refused
    /// dial. A pin mismatch never reaches here as `.tls` (it surfaces as `TerminalServiceTLSError`,
    /// classified elsewhere), so this cannot misclassify a mismatch.
    private static func isNetworkPathFailure(_ error: Error) -> Bool {
        guard let networkError = error as? NWError else { return false }
        switch networkError {
        case .dns, .tls: return true
        default: return false
        }
    }

    private static func isTransientInputTransportError(_ error: Error) -> Bool {
        if let code = transientPOSIXErrorCode(error),
            code == Int(EAGAIN) || code == Int(EWOULDBLOCK) || code == Int(ETIMEDOUT) || code == Int(ECONNRESET) || code == Int(ECONNABORTED)
                || code == Int(EPIPE) || code == Int(ECONNREFUSED) || code == Int(EBADF) || code == Int(ENOTSOCK) || code == Int(ENOTCONN)
                || isRouteLossPOSIXCode(code)
        {
            return true
        }
        // A DNS or handshake failure on the input transport is connection-level evidence, exactly like
        // a reset: see `isNetworkPathFailure`.
        if isNetworkPathFailure(error) { return true }
        switch error {
        // A cancellation is always this viewer's own doing — a stop, a superseded lifecycle — so it
        // carries nothing the user can act on.
        case is CancellationError: return true
        // `allCandidatesUnreachable` is the same retry class as a timeout: the endpoint resolver could
        // not reach the daemon at any of its addresses this instant, which a moment later it often can
        // (a Wi-Fi handoff, a tailnet path still coming up). It must not surface as a hard error.
        case SpacesDeviceAPIClientError.requestTimedOut, SpacesDeviceAPIClientError.allCandidatesUnreachable,
            SpacesDeviceAPIClientError.connectionClosed:
            return true
        case SpacesDeviceAPIClientError.requestFailed(let message, _):
            return message.localizedStandardContains("cancelled") || message.localizedStandardContains("timed out")
                || message.localizedStandardContains("The operation couldn’t be completed. Operation timed out")
                || message.localizedStandardContains("temporarily unavailable") || message.localizedStandardContains("bad file descriptor")
                || message.localizedStandardContains("socket operation on non-socket")
        default: return false
        }
    }

    /// The subset of `isTransientInputTransportError`'s shapes that are conclusive evidence the link
    /// itself is down, as opposed to a merely inconclusive client-side deadline (`.requestTimedOut`,
    /// handled separately at its call site) or a local, non-network condition (a cancelled send, a full
    /// send buffer, a bad local file descriptor) that resolves on its own without the stream being at
    /// fault. Mirrors the POSIX codes Mac's `SpacesDeviceClient.isDeviceAPITransportFailure` treats as
    /// transport failure rather than swallowing (`isRetryableLocalDeviceAPIPOSIXCode`); a raw POSIX
    /// `ETIMEDOUT` is connection-level by that same reasoning, distinct from the narrow client-deadline
    /// `.requestTimedOut` case above.
    private static func isConnectionLevelInputTransportError(_ error: Error) -> Bool {
        if let code = transientPOSIXErrorCode(error),
            code == Int(ETIMEDOUT) || code == Int(ECONNRESET) || code == Int(ECONNABORTED) || code == Int(EPIPE) || code == Int(ECONNREFUSED)
                || code == Int(ENOTCONN) || isRouteLossPOSIXCode(code)
        {
            return true
        }
        // A DNS or handshake failure is connection-level evidence, exactly like a reset: see
        // `isNetworkPathFailure`.
        if isNetworkPathFailure(error) { return true }
        // The peer closing the command connection under a send, before it decoded anything to answer
        // with, is link evidence exactly the same as `ECONNRESET`: the daemon never had a chance to
        // reject the request, so this cannot be folded into the "daemon answered and said no" swallow
        // below.
        if case SpacesDeviceAPIClientError.connectionClosed = error { return true }
        // `.requestFailed` is a decoded answer from a daemon that was reachable enough to decode the
        // request and respond, so no message text in it is link evidence, however it reads ("Timed out
        // waiting for the terminal to accept the send." is the daemon reporting a busy engine, not a
        // dead connection; see `TerminalControlHandling.swift`). That rejection still gets swallowed as
        // transient by `isTransientInputTransportError`; it just never tears the stream down here.
        return false
    }

    /// `ENOTCONN` belongs with the rest: a session's live-state stream is its own connection, outside the
    /// request transport that drops its socket when the app backgrounds, so it comes back from suspension
    /// dead and reports "socket is not connected" on the way to a reconnect that immediately succeeds.
    private static func isTransientReconnectError(_ error: Error) -> Bool {
        if let code = transientPOSIXErrorCode(error),
            code == Int(EAGAIN) || code == Int(EWOULDBLOCK) || code == Int(ETIMEDOUT) || code == Int(ECONNRESET) || code == Int(ECONNABORTED)
                || code == Int(EPIPE) || code == Int(ECONNREFUSED) || code == Int(ENOTCONN) || isRouteLossPOSIXCode(code)
        {
            return true
        }
        // A DNS or handshake failure ending the stream is transport-class evidence, exactly like a
        // refused dial: see `isNetworkPathFailure`.
        if isNetworkPathFailure(error) { return true }
        switch error {
        // A cancellation is always this viewer's own doing — a stop, a superseded lifecycle — so it
        // carries nothing the user can act on.
        case is CancellationError: return true
        // See `isTransientInputTransportError`: an unreachable-at-every-address failure is retryable,
        // so a reconnect attempt during a network change stays silent instead of banner-ing an error.
        // A stalled stream (the daemon's keepalives stopped arriving) is the same kind of failure: the
        // transport died under a connection that still looks open, and reconnecting is the whole fix.
        case SpacesDeviceAPIClientError.requestTimedOut, SpacesDeviceAPIClientError.allCandidatesUnreachable,
            SpacesDeviceAPIClientError.streamStalled, SpacesDeviceAPIClientError.connectionClosed:
            return true
        case SpacesDeviceAPIClientError.requestFailed(let message, _), SpacesDeviceAPIClientError.streamFailed(let message, _):
            return message.localizedStandardContains("cancelled") || message.localizedStandardContains("timed out")
                || message.localizedStandardContains("The operation couldn’t be completed. Operation timed out")
                || message.localizedStandardContains("temporarily unavailable")
        default: return false
        }
    }

    private static func isMissingLiveStateStreamError(_ error: Error) -> Bool {
        switch error {
        // Kept on the message: "no live state stream" shares the daemon's `.sessionNotAvailable` code
        // with an ended/unavailable session, so the code cannot single out the still-starting case.
        // See `isTerminalSessionUnavailableError` on why `.streamRejected` is matched alongside
        // `.streamFailed` here.
        case SpacesDeviceAPIClientError.requestFailed(let message, _), SpacesDeviceAPIClientError.streamFailed(let message, _),
            SpacesDeviceAPIClientError.streamRejected(let message, _):
            return message.localizedStandardContains("no live state stream")
        default: return false
        }
    }

    private static func isStartingSessionLaunchNotReadyError(_ error: Error) -> Bool {
        isMissingLiveStateStreamError(error) || isTerminalSessionUnavailableError(error)
    }

    private static func isTerminalNoLongerLiveError(_ error: Error) -> Bool {
        switch error {
        // See `isTerminalSessionUnavailableError` on why `.streamRejected` is matched alongside
        // `.streamFailed` here.
        case SpacesDeviceAPIClientError.requestFailed(let message, let code), SpacesDeviceAPIClientError.streamFailed(let message, let code),
            SpacesDeviceAPIClientError.streamRejected(let message, let code):
            // The daemon's `.sessionNotRunning` maps 1:1 to "is not running" / "is not live", so branch
            // on the code when the response carries one and fall back to the message otherwise.
            if let code { return code == .sessionNotRunning }
            return message.localizedStandardContains("terminal session")
                && (message.localizedStandardContains("not running") || message.localizedStandardContains("not live"))
        default: return false
        }
    }

    private static func isAttachmentNotFound(_ error: Error) -> Bool {
        guard case SpacesDeviceAPIClientError.requestFailed(_, let code) = error else { return false }
        return code == .notFound
    }

    /// The errno behind a failure, whichever way it is reported. Network.framework raises `NWError.posix`,
    /// which bridges to its own error domain rather than `NSPOSIXErrorDomain` — and the live-state stream
    /// is an `NWConnection`, so every errno it reports arrives that way. Reading only the POSIX domain
    /// made the classifiers above blind to stream failures: a socket the OS aborted during suspension
    /// carried `ECONNABORTED`, was listed as transient, and still reached the error banner.
    private static func transientPOSIXErrorCode(_ error: Error) -> Int? {
        if let networkError = error as? NWError, case .posix(let code) = networkError { return Int(code.rawValue) }
        let nsError = error as NSError
        guard nsError.domain == NSPOSIXErrorDomain else { return nil }
        return nsError.code
    }

    /// Whether this connect attaches before it subscribes. Only the stream's own confirmation excuses it:
    /// an attachment no stream snapshot has confirmed may already be gone, since an outage that outlasts
    /// the lease is exactly the case a redial has to recover from, and nothing else would notice
    /// afterwards — with no confirmed attachment there is none to lose, so the fresh stream's snapshot
    /// without this client reports nothing.
    ///
    /// Fetched state is deliberately not consulted. A `.state` read answered before the outage still lists
    /// an attachment the lease has since expired, and reading it here is what let such a redial skip its
    /// attach. Asking again for an attach the daemon already holds costs nothing:
    /// `attachViewerForCurrentLifecycle` serves one attach per lifecycle and returns immediately once this
    /// connection's own attach has landed.
    private var shouldAttachBeforeSubscribing: Bool {
        guard !isEndedState else { return false }
        return !hasSnapshotConfirmedAttachment
    }

    /// Applies a program's OSC 52 copy to this device's pasteboard when this client owns the session
    /// and the write is addressed to it.
    ///
    /// The payload fans out to every subscriber, so the target check is what makes it the owner's
    /// clipboard and nobody else's. Read from the incoming payload rather than `latestState`: the merge
    /// deliberately drops the field, so the write is applied exactly once, on arrival. Empty text is an
    /// OSC 52 clear, which empties the pasteboard.
    ///
    /// Ownership is read from the state this model already holds, never from the payload's own snapshot:
    /// the write can arrive out of order with the state around it, and the question being answered is
    /// whether this device owns the session NOW — an event's stale snapshot is not evidence of that.
    func applyClipboardWrite(from payload: GhosttyRemoteSessionStatePayload) {
        guard let clipboardWrite = payload.clipboardWrite else { return }
        guard clipboardWrite.targetClientID == remoteClient.id, activeOwnerClientID == remoteClient.id else { return }
        let pasteboard = pasteboardOverrideForTesting ?? .general
        pasteboard.items = []
        guard !clipboardWrite.text.isEmpty else { return }
        pasteboard.string = clipboardWrite.text
    }

    private var activeOwnerAttachment: TerminalAttachment? {
        guard !isEndedState else { return nil }
        return attachmentSnapshot.attachments.first(where: { $0.mode == .owner && $0.detachedAt == nil })
    }

    private var activeOwnerClientID: String? { activeOwnerAttachment?.clientID }

    /// The mode this client's live attachment is held in, as this snapshot records it, or `nil` when the
    /// snapshot carries no live attachment for this client.
    private func activeAttachmentMode(in snapshot: TerminalSessionAttachmentSnapshot?) -> TerminalAttachmentMode? {
        snapshot?.attachments.first { attachment in attachment.clientID == remoteClient.id && attachment.detachedAt == nil }?.mode
    }

    private func payloadByClearingScreenState(_ payload: GhosttyRemoteSessionStatePayload) -> GhosttyRemoteSessionStatePayload {
        GhosttyRemoteSessionStatePayload(
            sessionID: payload.sessionID, reason: payload.reason, emittedAt: payload.emittedAt, sessionStateRevision: payload.sessionStateRevision,
            sessionStateFlags: payload.sessionStateFlags, screenStateRevision: nil, runtimeState: payload.runtimeState,
            attachmentSnapshot: payload.attachmentSnapshot, title: payload.title, workingDirectory: payload.workingDirectory,
            outputByteCount: payload.outputByteCount, outputEndByteOffset: payload.outputEndByteOffset, renderUpdate: nil)
    }

    /// Hands one payload to the reduction pipeline without waiting for it to be applied. The live
    /// subscription's callback uses this: it runs at the session's flush rate, and nothing it does next
    /// depends on the payload having landed.
    ///
    /// - Parameter isOutOfBand: True for a payload that did not arrive on the session's stream — the
    ///   response to a direct `.state` read, which the reducer orders against what it has already reduced
    ///   so a delayed response cannot walk this viewer back to a screen it is already past. Stated by every
    ///   call site rather than defaulted: nothing on the wire distinguishes a fetch response from a
    ///   subscriber's initial, and the routes into this model disagree — the takeover response is a read
    ///   answer that must nonetheless apply in-band (see `takeOver`).
    ///
    /// - Parameter isCommandResponse: True for a payload that is a command's own answer rather than one the
    ///   stream delivered. Defaulted, unlike `isOutOfBand`, because the stream and the tests that stand in
    ///   for it are the ordinary carrier; the command routes state it.
    ///
    /// - Parameter attachAcknowledgementsWhenSubscribed: Non-nil for the first payload a subscription
    ///   delivers, carrying `attachAcknowledgementCount` as it stood when that subscription was opened.
    ///   That payload is the one that can report the loss of an attachment no snapshot ever confirmed, and
    ///   only for an attachment the count says the daemon had already applied by then; see
    ///   `applyReducedState`.
    func submitLatestState(
        _ payload: GhosttyRemoteSessionStatePayload, isOutOfBand: Bool, isCommandResponse: Bool = false,
        attachAcknowledgementsWhenSubscribed: UInt64? = nil, lifecycle: UInt64? = nil
    ) {
        submittedStateCount += 1
        stateSubmissionLifecycles[submittedStateCount] = lifecycle ?? viewerAttachmentLifecycle
        if isCommandResponse { commandResponseSubmissions.insert(submittedStateCount) }
        if let attachAcknowledgementsWhenSubscribed {
            firstSubscriptionPayloadAttachAcknowledgements[submittedStateCount] = attachAcknowledgementsWhenSubscribed
        }
        statePipeline.submit(payload, isOutOfBand: isOutOfBand)
    }

    /// Submits `payload` and returns the pipeline output that accounted for it, once that apply has run.
    /// The routes that read this model's own state immediately afterwards use this rather than
    /// `submitLatestState`: takeover asks whether it actually became the owner, and the connect
    /// bootstrap asks whether it is still connecting, and an apply that had not landed yet would answer
    /// both from the state the payload was meant to replace.
    ///
    /// The returned output is what the fetch route reads the reduction's verdict from
    /// (`refreshLatestState`), so how exactly it corresponds to `payload` matters. In general an apply
    /// stands for itself plus every submission the mailbox coalesced into it, so a waiter can be released
    /// by a later output than its own. It cannot happen here: a `.state` response is stamped `initial`
    /// (a live session's export) or `terminated` (an ended one's), and neither is output-shaped, which
    /// makes it a coalescing barrier in both directions — `ApplyMailbox.mayCollapse` requires the
    /// incoming output AND the pending one to be coalescible. So a fetch's output covers exactly its own
    /// submission, and the verdict read off it is that payload's own.
    ///
    /// The waiter is registered before the submit rather than after, so there is no window to guard: this
    /// body runs synchronously on the main actor (`withCheckedContinuation` inherits the caller's
    /// isolation and nothing here suspends), and the mailbox drain that resumes waiters always hops
    /// through a `Task`, so no apply can land between the two lines below.
    @discardableResult func applyLatestState(
        _ payload: GhosttyRemoteSessionStatePayload, isOutOfBand: Bool, isCommandResponse: Bool = false, lifecycle: UInt64? = nil
    ) async -> TerminalRemoteStateReductionOutput {
        let target = submittedStateCount + 1
        return await withCheckedContinuation { continuation in
            stateApplyWaiters.append((target: target, continuation: continuation))
            submitLatestState(payload, isOutOfBand: isOutOfBand, isCommandResponse: isCommandResponse, lifecycle: lifecycle)
        }
    }

    /// Accounts one apply against every submission it stands for, and releases whoever was waiting on
    /// those submissions with the output that covered them. Runs for every output the pipeline hands
    /// back, including the ones a stopped model drops, so a stop can never strand an `applyLatestState`
    /// caller.
    private func noteStateApplied(_ output: TerminalRemoteStateReductionOutput) {
        appliedStateCount += UInt64(output.coalescedAwayCount) + 1
        let applied = appliedStateCount
        stateSubmissionLifecycles = stateSubmissionLifecycles.filter { $0.key > applied }
        commandResponseSubmissions = commandResponseSubmissions.filter { $0 > applied }
        firstSubscriptionPayloadAttachAcknowledgements = firstSubscriptionPayloadAttachAcknowledgements.filter { $0.key > applied }
        guard !stateApplyWaiters.isEmpty else { return }
        let released = stateApplyWaiters.filter { $0.target <= applied }
        stateApplyWaiters.removeAll { $0.target <= applied }
        for waiter in released { waiter.continuation.resume(returning: output) }
    }

    /// Applies one payload the pipeline reduced. Everything left here needs the main actor: the model's
    /// observable state, the clipboard one-shot, the resync request, and the metrics.
    private func applyReducedState(_ output: TerminalRemoteStateReductionOutput) {
        defer { noteStateApplied(output) }
        let incomingPayload = output.incomingPayload
        // The one-shot runs before lifecycle rejection: a clipboard write is an event, not session state,
        // and the direct `.state` refresh runs alongside the live subscription, so a refresh can install
        // newer state before an older stream event carrying the copy arrives. It reads ownership from the
        // state installed so far, which is why it runs ahead of the `latestState` move further down. A
        // payload reduced after `beginStop` still carries a copy the user made before navigation, so the
        // write must land even though its stale session state will not.
        applyClipboardWrite(from: incomingPayload)
        let applicationSubmission = appliedStateCount + UInt64(output.coalescedAwayCount) + 1
        // A command's answer is never collapsed away (its reason is a barrier and it carries no frame), so
        // when one is among the submissions this output accounts for it is this output's own.
        let isCommandResponse = commandResponseSubmissions.contains(applicationSubmission)
        // A subscription's first payload, unlike a command's answer, can be collapsed away: the mailbox
        // lets any newer full frame absorb a pending output, and then only the survivor's number is asked
        // about here. So the question is asked of the whole span of submissions this output accounts for.
        // The survivor answers for them: it carries the newer attachment snapshot, which is at least as
        // new as the first payload's, so reading the attachment out of it is reading the more current
        // fact under the same causal ordering the first payload earned (an omission at or after the point
        // the count below dates the export to is a real sweep, not an unapplied attach). The mailbox itself
        // is left alone deliberately: making the
        // initial reason a barrier would keep an extra frame on the open paint path, and the pipeline is
        // shared with the macOS pane, while this accounting is the client's own.
        // Judged here rather than when the payload was submitted, because the attachment the rule is about
        // is the one `attachmentIdentity` names now: a re-attach acknowledged between the submission and
        // this apply is exactly the attachment an export older than it cannot speak to.
        // The range can hold two markers: a first payload still pending when its stream disconnected, and
        // the replacement subscription's own first frame collapsing into the same output. The newest of
        // them is the one that answers, for the same reason the collapse survivor answers for the span at
        // all -- the attachment snapshot being read out is that survivor's, which the newest subscription
        // is the one to have dated. Taking the older marker would date this export to a subscription that
        // did not produce it, so an initial export that really does report the loss would be read as
        // silence and the client would sit attached to nothing until the next redial. `max(by:)` on the
        // key, never `first(where:)`: a dictionary's iteration order is unspecified.
        let newestFirstSubscriptionPayloadInSpan = firstSubscriptionPayloadAttachAcknowledgements.filter {
            $0.key > appliedStateCount && $0.key <= applicationSubmission
        }.max { $0.key < $1.key }
        let canSettleAcknowledgedAttachment = newestFirstSubscriptionPayloadInSpan?.value == attachAcknowledgementCount
        let applicationLifecycle = stateSubmissionLifecycles[applicationSubmission]
        guard applicationLifecycle == nil || applicationLifecycle == viewerAttachmentLifecycle else {
            trace("drop_state_from_stale_lifecycle submission=\(applicationSubmission)")
            return
        }
        // A stopped model has already released the stream, the queued input, and the ownership state this
        // would touch; a payload the pipeline was still reducing when `beginStop` ran must land nowhere
        // rather than resurrect an attachment the stop tore down. Ordering is unaffected: the pipeline
        // keeps chaining, so a later `start()` resumes from the same reduction chain.
        guard !isStopping else { return }
        // A `clipboard_write` payload carries nothing else to apply — the reason exports no screen state,
        // and its runtime/attachment snapshot is a repeat of the output turn that carried the escape
        // sequence — so the pipeline reduces nothing for it. Reducing an out-of-order one would rewind
        // `latestState` to the event's timestamp and could hand ownership back to whoever held it then.
        guard let reduction = output.reduction else { return }
        let applyStartedAt = Date()
        let payload = reduction.payload
        let wasOwner = isOwner
        let wasTakingOver = isBusy || isAwaitingTakeoverConfirmation
        // Covers a resync inherited from an output the apply mailbox coalesced away: the superseded frame
        // is not worth drawing, but the full frame its failed delta could not build is.
        //
        // The ordering the resync is owed at comes from this output's own decoded update even when the
        // request was inherited from an output the mailbox coalesced away: the surviving output is never
        // older than the one it replaced, so its target is at or past the failure's, and an output with no
        // decodable target records `unknown`, which no frame retires.
        if output.requestsResync { requestRenderUpdateResync(owedBy: .forFailedUpdate(reduction.decodedUpdate)) }
        // A materialized frame that covers the failure the pending resync was armed for repaired the chain,
        // so that resync is no longer owed. `frameToApply` is the signal rather than the stored payload's
        // snapshot: the stored payload carries a frame forward through every merge, including the frameless
        // payloads that follow a break, while this is non-nil only for a payload whose own render update
        // decoded and applied. Covering the failure is what makes the retirement sound — a fetch answered
        // before the failure was owed lands a frame that applies and yet leaves the client behind the
        // session (see `TerminalResyncOwedOrdering`). Ordered after the request above so an output that
        // both carries a frame and inherits a coalesced-away resync retires that request rather than
        // leaving it armed.
        if let frame = reduction.frameToApply, let owed = owedRenderUpdateResyncOrdering,
            owed.isSatisfied(byFrameOwnerEpoch: frame.ownerEpoch, sessionRevision: frame.sessionRevision)
        {
            cancelTrailingRenderUpdateResync()
        }
        latestState = reduction.storedPayload
        // A frameless or refused reduce carries the prior snapshot forward untouched, so it must not
        // refresh the snapshot's provenance: only a payload whose own render update decoded and applied
        // (`frameToApply != nil`) gets credit for this lifecycle, matching `latestStateLifecycle`'s doc.
        if let appliedFrame = reduction.frameToApply {
            latestStateLifecycle = viewerAttachmentLifecycle
            heldFrameIdentity = TerminalHeldFrameIdentity(frame: appliedFrame)
        }
        var lostAttachment = false
        // Whether the attachment this payload took away was the one holding this session's ownership.
        var didLoseOwnerAttachment = false
        // A payload the reducer refused whole carries the attachment snapshot as it was when the `.state`
        // read was answered, which is before whatever superseded it — a handoff, or this device's own
        // attach. Reading it here would rewrite this client's attachment from that pre-handoff snapshot
        // (leaving the next dismissal with nothing to detach, and the next connect free to skip attaching)
        // and clear a takeover this payload has no say over. `storedPayload`, which every other line below
        // reads through `latestState`, is the previous state untouched, so the refusal changes nothing.
        if !reduction.isRefusedPayload, payload.attachmentSnapshot != nil {
            // `isBusy` is not touched here, so this derives whichever case a concurrently in-flight
            // `takeOver()` currently holds instead of assuming the attempt is settled.
            takeoverAttemptState = TerminalViewerTakeoverAttemptState(isBusy: isBusy, isAwaitingTakeoverConfirmation: false)
            let attachedMode = activeAttachmentMode(in: payload.attachmentSnapshot)
            let isStillAttached = attachedMode != nil
            // Only a payload that is evidence about the attachment this client holds now may write the
            // confirmation or report its loss; see `isAttachmentEvidence`.
            let isAttachmentEvidence = isAttachmentEvidence(output, payload: payload, isCommandResponse: isCommandResponse)
            if isAttachmentEvidence {
                // What this payload can take away is normally the attachment the stream confirmed, and
                // nothing else: an attach the daemon acknowledged but has not broadcast yet is genuinely
                // missing from payloads emitted before it landed. The first payload of a subscription is
                // the exception when the acknowledgement predates it (`canSettleAcknowledgedAttachment`),
                // because then it cannot be one of those: the daemon builds a subscriber's initial export
                // on the same engine actor that applied this client's attach, so an initial export with no
                // row for this client is the daemon saying the attachment is gone -- the stale-client sweep
                // having reached an overdue lease in the gap between the acknowledgement and the export,
                // which is exactly the window a re-attach on a redial cannot renew (the daemon applies
                // nothing, and so touches no lease and broadcasts nothing, when a re-attach asks for the
                // mode the attachment already has). Left unread, the client sits attached to nothing with
                // its input refused until the next resume or redial. An attach acknowledged after this
                // subscription was opened is the case that ordering rules out, and it is a real one: the
                // connect's own bootstrap read reports the loss on this same connection and re-attaches
                // while the initial export is still in flight.
                let isAcknowledgedAttachmentThisPayloadSettles = canSettleAcknowledgedAttachment && attachmentIdentity.isAcknowledged
                lostAttachment = (hasSnapshotConfirmedAttachment || isAcknowledgedAttachmentThisPayloadSettles) && !isStillAttached
                // Read before the write below, which is the payload that takes the attachment away: what
                // the recovery reclaims is the ownership the lost attachment held, not whatever this
                // client believes about ownership now, since a read answered after the expiry can already
                // have reported the session ownerless.
                // With no confirmation to read the mode off, the ownership this client held going into this
                // payload is what says whether the dropped attachment was the owner's -- the same rule the
                // redial applies to an attachment no snapshot confirmed. `wasOwner`, not `isOwner`: this
                // payload is the one that took the attachment away, and `latestState` has already moved to
                // it, so reading ownership now would read the session the loss left rather than the one the
                // lost attachment held.
                didLoseOwnerAttachment = lostAttachment && (snapshotConfirmedAttachmentMode ?? (wasOwner ? .owner : .viewer)) == .owner
                snapshotConfirmedAttachmentMode = attachedMode
                unjudgedAttachmentCandidate = nil
            } else if !output.isOutOfBand, !isCommandResponse, let attachedMode,
                let entry = payload.attachmentSnapshot?.clients.first(where: { $0.id == remoteClient.id })
            {
                // The stream named this client and the identity could not say which attachment it named.
                // Held for the acknowledgement in flight to judge (`armConfirmationFromUnjudgedCandidate`).
                // Only the stream's own payloads are kept: a command's answer is the daemon replying to
                // this client and never confirms an attachment, whichever order it lands in.
                unjudgedAttachmentCandidate = (connectedAt: entry.connectedAt, mode: attachedMode)
            }
            // A snapshot writes the attachment fact when it shows the attachment, and when it is the
            // payload that takes a confirmed attachment away (`lostAttachment`). It says nothing about an
            // attach the daemon acknowledged but has not broadcast yet: the daemon publishes the
            // attachment only once the attach lands, so payloads emitted before it keep arriving with a
            // snapshot that predates it, and letting one of those clear the fact would leave a viewer that
            // is genuinely attached believing it is not -- so the dismissal would skip its detach and
            // strand the attachment on the daemon until its lease expires.
            // Gated on evidence for the same reason the confirmation is, and the loss it reads is why:
            // a command's own answer carries the session as the daemon loaded it for that command, which
            // can predate an expiry this client has already read -- the reply and the expiry broadcast sit
            // in the mailbox together and the drain applies both inside one main-actor turn, the reply
            // last. Allowed to write this fact, it would put the attachment back up under the re-attach the
            // expiry just scheduled, and that re-attach, which cannot run until the drain yields, would
            // exit at its own `guard !hasAttachedToSession` and leave a quiet terminal detached with its
            // input refused until the next resume or redial. The attach's own acknowledgement writes the
            // fact directly (`attachViewerForCurrentLifecycle`), so nothing else needs to.
            if isAttachmentEvidence, isStillAttached || lostAttachment {
                hasAttachedToSession = isStillAttached
                if !isStillAttached { noteAttachmentDropped() }
            }
            // Who owns this session is a fact about this client's own attachment, since a takeover rewrites
            // the mode of both clients' attachments, and every state that names an owner says it whichever
            // way it arrived — a read and a command's own answer included, unlike the attachment's
            // existence, which only the stream can speak to. So a confirmed attachment's mode follows the
            // owner the session reports, both ways, while the confirmation itself is left to the stream:
            // an owner confirmation left standing past another client's takeover would make the next expiry
            // read as the loss of an ownership that client has held since, and the recovery would take a
            // live session away from it; a viewer confirmation left standing past this client's own
            // acknowledged takeover would make that expiry read as a viewer's loss, so the recovery would
            // come back a viewer and leave the terminal ownerless — the daemon applies a takeover when it
            // answers it, and the stream's own broadcast of it can be lost to an outage that outlasts the
            // lease.
            if snapshotConfirmedAttachmentMode != nil, let owner = activeOwnerClientID {
                snapshotConfirmedAttachmentMode = owner == remoteClient.id ? .owner : .viewer
            }
            // This is the first authoritative snapshot a reconnect's armed reattach check settles
            // against, from whichever source produced it: the bootstrap read's own reduction, or the
            // subscription's stream payload when the bootstrap read answered nothing (a request failure,
            // or its fixed timeout) before the stream did. See `TerminalReattachCheckAfterReconnect`'s
            // doc comment for why deciding here, rather than fixing the decision to the bootstrap read
            // alone, is what covers both sources with one rule.
            // Cleared here unconditionally, the moment it is read, regardless of whether a reattach
            // actually starts below: this call site runs once per snapshot (hundreds a second under a
            // streaming agent), so leaving the check itself set as an "in flight" signal would have this
            // same `if let` spawn a brand new recovery on every later snapshot that arrives while an
            // earlier one is still running.
            // `applicationSubmission` (computed above, before this apply's own `noteStateApplied` runs)
            // names the highest submission this output stands for. A reconnect keeps the same
            // `viewerAttachmentLifecycle` and the same remote client as the connection it replaces, so a
            // snapshot that connection submitted just before disconnecting can still land here after this
            // reconnect's own arm and pass both those checks; only the submission boundary distinguishes
            // it, since it is a fact about when the snapshot was produced rather than what it names. A
            // submission at or below the boundary predates this reconnect and is left unconsumed: the
            // check stays armed for whichever later snapshot (this reconnect's own bootstrap read or
            // stream) actually settles it.
            if let reattachCheck = reattachCheckAfterReconnect, applicationSubmission > reattachCheck.submissionBoundary {
                reattachCheckAfterReconnect = nil
                // One recovery owns a lost attachment, whichever way the loss was learned, and it is the
                // one below: it records the ownership the attachment held as an intent that survives a
                // failed re-attach and the redial behind it, and settles it once this client holds an
                // attachment again under the ownerless-only rule. So this check contributes the fact only
                // it has, the ownership this client held going into the connect, and hands the recovery
                // itself over rather than running a second one beside it. It stands down outright when
                // this same payload is the loss (the call below is the same recovery, with a confirmation
                // to read the dropped mode off) or when a reclaim is already owed, which is what keeps a
                // reconnect from sending a second attach and making a second ownership decision.
                // Read off this snapshot rather than off `hasAttachedToSession`, which only a stream
                // payload writes: the reason a `.state` read is not evidence in general is that its answer
                // can land ahead of an older stream payload still queued behind it, and the submission
                // boundary above is exactly the fact that rules that out here. So a settling snapshot past
                // the boundary answers for this reconnect whichever source produced it, which is what lets
                // a bootstrap read report a daemon restart without waiting for a stream payload that a
                // quiet session may not send for minutes.
                if !lostAttachment, pendingExpiredAttachmentReclaim == nil,
                    isCurrentStateRefresh(lifecycle: reattachCheck.lifecycle, clientID: reattachCheck.clientID),
                    activeAttachmentMode(in: payload.attachmentSnapshot) == nil, !isEndedState
                {
                    // The same trio the resume's own `notFound` recovery writes before it re-attaches: the
                    // attachment is gone, so the fact, the confirmation the stream published for it and the
                    // identity all end with it. Left standing, the subscription's own first payload would
                    // arrive against a confirmation for an attachment that is over and read as a second
                    // loss, sending a second attach behind this one.
                    hasAttachedToSession = false
                    snapshotConfirmedAttachmentMode = nil
                    noteAttachmentDropped()
                    reattachAfterLosingAttachment(reclaimingOwnership: reattachCheck.wasOwner)
                }
            }
        }
        if isEndedState {
            cancelAllConnectAttempts()
            // Nothing is owed a session that has ended: there is no ownership left to reclaim.
            pendingExpiredAttachmentReclaim = nil
            endedStateTask?.cancel()
            endedStateTask = nil
            // The ended notice is what the view reports from here on, and no stream frame can ever arrive
            // to clear the outage for an ended session.
            clearConnectionOutage()
            cancelTrailingRenderUpdateResync()
            bufferedInputFlushTask?.cancel()
            bufferedInputFlushTask = nil
            scrollCoalescer.cancel()
            // The replay is kept: an ended pane's own scrollback is this same replay, and its bytes are
            // still the session's history. Only the screen goes back, to the frozen final frame.
            leaveLocalScrollMode(reason: "session_ended")
            cancelQueuedInputSends()
            ownershipSynchronizationTask?.cancel()
            ownershipSynchronizationTask = nil
            bufferedInputText = ""
            viewportSize = nil
            lastSentResizeSize = nil
            resizeSerial = 0
            needsOwnershipSynchronizationAfterCurrentRun = false
            ownerRecoveryGraceDeadline = nil
            ownerRenderEpochState = nil
            // The session is over: its final transcript is what this view shows from here on, and a
            // screen from before it ended is neither what to draw nor worth keeping for a next open.
            clearRetainedScreenPaint()
            retainedScreens.drop(sessionID: session.id)
            reportedOwnerReadyEpochID = nil
            reportedOwnerNonblankEpochID = nil
            connectionState = .idle
            takeoverAttemptState = .none
            hasConfirmedOwnerInputReadiness = false
            isInputSurfaceReady = false
            ownershipSyncState = .idle
        }
        let isOwnerAfterMerge = isOwner
        // Same rule for the screen: a refused payload's render snapshot belongs to a session generation
        // the reducer just refused, so feeding it to the owner render epoch would repaint this viewer with
        // stale geometry the pane has already moved past.
        // The open hold defers the FIRST paint until it releases, whatever grid the payload carries: the
        // hold releases on the frame at the grid the surface last reported, so anything reaching here
        // before that is a screen at a grid the viewer has moved past and painting it is the reflow this
        // hold exists to remove. A barrier still
        // applies while the pipeline holds, so this is where such a payload's screen is kept off the
        // surface; everything else on it lands as usual.
        // The post-submit release runs on the pipeline's consumer thread with nothing ordering it against
        // this apply: the mailbox schedules its drain inside `submit`, before `didSubmit` runs, so for a
        // barrier payload this apply can outrun the release. If the gate below then read the hold as still
        // armed it would refuse the one paint the hold was waiting for, and the frame would be consumed
        // with nothing queued to repaint it until the bounded timeout. So the matching frame completes the
        // release itself, here, before the gate reads it — the same one-shot the post-submit hook runs,
        // whichever side gets there first. Evaluated against the viewport as it is at apply time, which is
        // also what keeps a frame the surface has already moved past from releasing anything. The
        // stale-lifecycle drop above keeps a previous lifecycle's payload from ever reaching this.
        //
        // `payload.renderSnapshot != nil` mirrors the paint gate below: while the mailbox holds, a
        // frameless screen-only output can inherit a coalesced-away entry's `frameToApply` and then
        // absorb a barrier, draining while the hold is still armed — an apply that carries a matching
        // frame it cannot paint. Releasing on it would end the hold with no paint and cancel the bounded
        // timers, so such an apply leaves the hold alone and the viewport-report and timeout paths keep
        // covering it (both paint the stored frame when they release).
        if !reduction.isRefusedPayload, payload.renderSnapshot != nil, let frame = reduction.frameToApply,
            openScreenHold.releaseForApplyingMatchingFrame(columns: frame.columns, rows: frame.rows)
        {
            trace("open_screen_hold_release reason=apply_matching_frame")
            logFirstPaint(
                holdReleasedBy: "matching_frame", columns: frame.columns, rows: frame.rows, frame: reduction.decodedUpdate?.kind.rawValue ?? "full")
        }
        let holdsFirstPaint = openScreenHold.isHolding && ownerRenderEpochState == nil
        if !reduction.isRefusedPayload, isOwnerAfterMerge, payload.renderSnapshot != nil, !holdsFirstPaint {
            if ownerRenderEpochState == nil || !wasOwner { beginOwnerRenderEpoch(from: payload) } else { updateOwnerRenderSnapshot(from: payload) }
        }
        // The reduce loop ends the hold without going through the main actor, so the bound armed with it is
        // retired here instead of being left to fire six seconds into a session that is already painting.
        if openScreenHoldTimeoutTask != nil, !openScreenHold.isHolding { cancelOpenScreenHoldTimers() }
        if isOwnerAfterMerge, wasTakingOver {
            takeoverAttemptState = .none
            trace("takeover_confirmed_by_stream")
        }
        if !isOwnerAfterMerge {
            // The frame this model holds was exported for the ownership it just lost, so drop it from the
            // state the viewer presents. Only this main-actor mirror is cleared; the pipeline's reduction
            // chain is left alone. That is not because `merged(with:)` scrubs the render update out of the
            // chain across the handoff — it does not: `ownerChanged` only gates the one merge where the
            // incoming payload itself carries the new attachment snapshot, so the pipeline's own
            // `previousPayload` can still be carrying a render update stamped with the old owner epoch, and
            // the very next frameless payload merges that value straight back in (`ownerChanged` reads
            // false on every merge afterwards, since the attachment snapshot no longer changes). What
            // actually keeps a stale frame off the screen is the owner-epoch gate on both ends of the wire:
            // the daemon's `GhosttyRenderUpdateFactory.canDelta` refuses to build a delta once the export
            // baseline's `ownerEpoch` no longer matches the frame's, forcing the first export after a
            // handoff to a full frame (`GhosttyRenderUpdate.swift`), and `GhosttyRenderUpdateApplier`
            // enforces the same equality when applying a delta on this client, so a delta stamped for an
            // epoch this client's baseline never saw throws `ownerEpochMismatch` and drives a resync
            // instead of drawing it.
            if wasOwner, !isEndedState, let latestState { self.latestState = payloadByClearingScreenState(latestState) }
            // The screen this model was holding went with the ownership, so it holds no frame to confirm.
            heldFrameIdentity = nil
            hasConfirmedOwnerInputReadiness = false
            isInputSurfaceReady = false
            lastSentResizeSize = nil
            ownerRenderEpochState = nil
            // The frame the replay was drawn over went with the ownership, so the local screen goes back
            // too. The replay itself is kept: its bytes are the session's history whoever owns it.
            leaveLocalScrollMode(reason: "not_owner")
            // A session another client actively owns is not mirrored here at all (the viewer shows its
            // "limited to the active owner" text instead of a screen), so a retained screen is replaced
            // by that text and dropped from the store: it was exported for ownership this device no
            // longer has. An ownerless session is left alone: this open may still take it over, and until
            // then the retained screen is the best thing to show.
            //
            // An owner that is one of this app's own viewers is not another device and ownership never
            // moved, so that screen stays. It is matched against every client id this app has minted
            // rather than only this run's, because the id the daemon reports lags a lifecycle: a detail
            // that is stopped and restarted, or swiped away and reopened before the asynchronous detach
            // lands, is still listed under the previous run's client. Reading that as another device
            // would drop the screen this open just painted, for good.
            if let activeOwnerClientID, !retainedScreens.ownViewerClientIDs.contains(activeOwnerClientID) {
                clearRetainedScreenPaint()
                retainedScreens.drop(sessionID: session.id)
            }
            needsOwnershipSynchronizationAfterCurrentRun = false
            ownershipSynchronizationTask?.cancel()
            ownershipSynchronizationTask = nil
            reportedOwnerReadyEpochID = nil
            ownershipSyncState = .idle
        }
        isSessionUnavailable = false
        errorMessage = nil
        connectionState = .idle
        // ~20 string conversions per payload on a path that runs at the session's flush rate, so the
        // dictionary is built only when something is listening. `emittedAt` is parsed inside the same
        // gate for the same reason: it feeds nothing but these metrics.
        if SpacesDeviceTerminalPerformanceLogger.isEnabled() {
            let emittedAt = GhosttyRemoteSessionStateTimestamp.date(from: payload.emittedAt) ?? Date()
            let decodedFrame = reduction.frameToApply
            let decodedUpdate = reduction.decodedUpdate
            var renderUpdateAttributes = GhosttyRenderFrameMetrics.attributes(
                reason: payload.reason, frame: decodedFrame, frameByteCount: incomingPayload.renderUpdate?.count, decodeMS: output.reduceMS,
                outputByteCount: payload.outputByteCount, screenStateRevision: payload.screenStateRevision,
                dropped: incomingPayload.renderUpdate == nil ? nil : decodedFrame == nil,
                dropReason: reduction.dropReason ?? (incomingPayload.renderUpdate != nil && decodedFrame == nil ? "decode_failed" : nil),
                renderMode: renderMode, frameKind: decodedUpdate?.frameKindMetricValue, baseRevision: decodedUpdate?.baseRevision,
                targetRevision: decodedUpdate?.targetRevision ?? payload.screenStateRevision,
                appliedRevision: decodedFrame == nil && incomingPayload.renderUpdate != nil ? nil : payload.screenStateRevision,
                applyMS: TerminalPerformance.elapsedMS(since: applyStartedAt), operationCount: decodedUpdate?.operationCount,
                changedCellCount: decodedUpdate?.changedCellCount, scrollOperationCount: decodedUpdate?.scrollOperationCount,
                fullFrameFallbackReason: decodedUpdate?.fallbackReason, droppedDeltaCount: reduction.dropReason == nil ? nil : 1,
                resyncCount: output.requestsResync ? 1 : nil)
            renderUpdateAttributes["owner_before"] = wasOwner ? "1" : "0"
            renderUpdateAttributes["owner_after"] = isOwnerAfterMerge ? "1" : "0"
            renderUpdateAttributes["render_update"] = incomingPayload.renderUpdate == nil ? "0" : "1"
            // `incomingPayload.renderUpdate` is already-decoded `Data` (`GhosttyRemoteSessionState
            // .renderUpdate`'s `.encodedData`, decoded from the wire's base64 field by `JSONDecoder` before
            // this payload ever reaches here), so this and the event's own `count:` below are the codec
            // blob's bytes: base64 undone, the DEFLATE body still compressed. That is neither the larger
            // base64 string the wire carried nor the larger body the codec inflates to. Recovering the wire
            // size would mean capturing the base64 string's length before decoding, upstream of this model
            // entirely, and the inflated size lives inside the codec; neither is already in hand here, so
            // neither is computed for a metric.
            renderUpdateAttributes["render_update_bytes"] = String(incomingPayload.renderUpdate?.count ?? 0)
            // The payloads this apply superseded report nothing of their own; this is their trace.
            renderUpdateAttributes["coalesced_applies"] = String(output.coalescedAwayCount)
            logPerformanceEvent(
                name: "render_frame_payload_receive", elapsedMS: TerminalPerformance.elapsedMS(since: emittedAt),
                count: incomingPayload.renderUpdate?.count, attributes: renderUpdateAttributes)
        }
        trace(
            "apply_state reason=\(payload.reason) owner_before=\(wasOwner ? 1 : 0) owner_after=\(isOwnerAfterMerge ? 1 : 0) awaiting_takeover=\(isAwaitingTakeoverConfirmation ? 1 : 0) runtime=\(traceSize(columns: latestState?.runtimeState?.columns, rows: latestState?.runtimeState?.rows)) frame=\(traceSize(columns: latestState?.renderSnapshot?.columns, rows: latestState?.renderSnapshot?.rows)) screen_revision=\(latestState?.screenStateRevision.map(String.init) ?? "nil") owner_client=\(traceOwnerID(latestState?.attachmentSnapshot))"
        )
        // `ownerRenderEpochState` stays nil for as long as the open hold defers the first paint, so it is
        // not on its own the "this owner still needs its handshake" signal it is outside the hold:
        // rescheduling on it would cancel and restart the synchronization debounce on every payload of the
        // open burst, and the resize the hold is waiting for would never be sent.
        if isOwnerAfterMerge, !wasOwner || (ownerRenderEpochState == nil && !openScreenHold.isHolding) {
            beginOwnerRecoveryGracePeriod()
            scheduleOwnershipSynchronization()
        }
        // Kept whether or not the frame is painted: a client showing its replay paints it again when the
        // user leaves the replay, and the stamps are what line the replay up with the host's rows. Not
        // gated on a painted epoch: a quiet session can deliver its only frame before the first paint
        // (the open hold, or a viewport report that follows the frame), and no later frame would restore
        // a stamp dropped here, leaving every replay unaligned against the rows the user sees.
        if !reduction.isRefusedPayload, let liveFrame = reduction.frameToApply { noteLiveFrame(liveFrame) }
        // Covers a clear issued by any other client, whose only news of it is this payload: the daemon
        // records the clear in the transcript and broadcasts it under this reason, stamping no transcript
        // end, so `outputCarriesNewLocalScrollbackOutput` reads it as nothing new and a replay built
        // before it would keep the rows the clear removed. Ahead of the gated call below because a client
        // that is not the owner paints no epoch of its own and would never reach it. Asked of the union of
        // this apply and everything the mailbox folded into it, because a clear the main actor was too
        // busy to apply on its own arrives folded into the next full frame, whose own reason says nothing
        // about it.
        if output.reportsClearScreen { discardLocalScrollback(reason: "clear_screen") }
        // Armed off what is actually on this client's screen: a live epoch, or an ended session's frozen
        // final frame. A retained screen from a previous open is deliberately not enough, since it can
        // describe a grid this session has already left. Asked of the ended surface itself rather than of
        // `endedRender`, which steps aside while a replay is on screen; the replay is built from the very
        // frames tracked here, so it must keep tracking them while it is being read.
        if let renderSnapshot = latestState?.renderSnapshot, ownerRenderEpochState != nil || shouldRenderEndedTerminalSurface {
            notePaintedFrameForLocalScrollback(renderSnapshot, carriesNewOutput: outputCarriesNewLocalScrollbackOutput(output))
        }
        if lostAttachment { reattachAfterLosingAttachment(reclaimingOwnership: didLoseOwnerAttachment) }
        attemptAutomaticTakeoverIfNeeded()
        releaseOpenScreenHoldIfNoViewportFrameIsComing()
    }

    /// Re-attaches this viewer after an authoritative attachment snapshot showed its attachment gone.
    ///
    /// The daemon detaches a remote client whose lease elapsed (stale-client expiry) and answers that
    /// client's next heartbeat with `notFound`, but the heartbeats an attached viewer relies on are sent
    /// by the daemon's own subscription relay, which discards the answer. What the client does see is the
    /// broadcast the expiry emits before it returns: an attachment snapshot with this client's row gone.
    /// Without this reaction that leaves the viewer a zombie — output still streams over a subscription
    /// nothing tore down, while input is rejected and no path re-attaches, because both paths that would
    /// (the connect bootstrap's `shouldAttachBeforeSubscribing` and the foreground resume's heartbeat)
    /// only run on a reconnect or a scene resume that may never come.
    ///
    /// Fires exactly once per attached -> detached transition, so a backlog of pre-attach payloads cannot
    /// stack one attach per payload. A re-attach that throws hands recovery to `scheduleReconnect`, the
    /// model's one redial path, rather than retrying here: it retires the in-flight attempts and cancels
    /// their stream handles, so the subscription this viewer is still reading output over goes down the
    /// way a failed link takes it down, and the connect bootstrap behind it attaches again through
    /// `shouldAttachBeforeSubscribing`, paced by the delay every other connect failure uses. A retry loop
    /// here would be a second recovery mechanism with its own pacing racing that one, and it would leave
    /// the viewer reading a subscription whose client the daemon does not know about.
    ///
    /// The same recovery answers for a reconnect, which learns the identical fact a different way: a
    /// client that held an attachment going into a connect arms `TerminalReattachCheckAfterReconnect`, and
    /// the first authoritative snapshot that connect applies settles it. A daemon restart is what that
    /// looks like (its start wipes every `terminal_clients` and `terminal_attachments` row), and so is a
    /// lease expiry during an outage that outlived it. The check contributes only the fact it alone holds,
    /// the ownership this client had going into the connect, and hands the recovery over rather than
    /// running a second one beside it: a reconnect that re-attached on its own would send a second attach
    /// and make a second ownership decision beside this one's reclaim intent. The Mac pane's `refreshNow`
    /// (`TerminalSessionPaneViewController`, `attachmentModeToRequest`) re-attaches under the identical
    /// condition.
    ///
    /// The attach itself is always `.viewer`, like every other attach this model makes: ownership on iOS
    /// is a separate takeover. A client that held the owner attachment when it was detached
    /// (`reclaimingOwnership`) takes the session back afterwards through the ordinary automatic-takeover
    /// path, the same reclaim the foreground resume performs for a lease-expired owner — but only while
    /// the session is still ownerless, so a client that legitimately took over in the meantime keeps it
    /// and this viewer stays a viewer. The takeover is ordered behind the attach because the daemon
    /// rejects a takeover from a client with no attachment row. It carries the rest of
    /// `attemptAutomaticTakeoverIfNeeded`'s gates too — everything except the once-per-open one-shot,
    /// which a fresh detachment is a legitimate new reason to spend: it stands down while a foreground
    /// resume is pending, since that evaluation owns the one ownership decision per foreground cycle and
    /// performs this very reclaim itself when its heartbeat comes back `notFound`, and it stands down
    /// once the daemon has said this terminal no longer exists, which no dial of any kind can change. A
    /// takeover that fails transiently goes to the same redial the attach failure does, since a reclaim
    /// whose takeover never reached the daemon is as unfinished as one whose attach did not.
    private func reattachAfterLosingAttachment(reclaimingOwnership: Bool) {
        // Demo Mode renders a recorded session read-only and its backend owns no attachment to lose.
        guard !isDemoMode else { return }
        guard !isStopping, !isEndedState, !isSessionUnavailable else { return }
        trace("reattach_after_lost_attachment reclaim=\(reclaimingOwnership ? 1 : 0)")
        // Recorded here, where the loss is detected, and never once the attach below returns: everything
        // the ownership decision must not be read from has already moved on by then (a `.state` read
        // answered after the expiry, a heartbeat the shared command channel runs the moment this attach
        // frees it, another client's takeover), and the decision itself may be made somewhere else
        // entirely — by the foreground evaluation this lands under, or by the connect bootstrap of the
        // redial an attach failure hands recovery to.
        // A takeover still in flight (`isBusy`) counts as owning the dropped attachment, the same rule
        // the redial in `connect()` applies: the daemon takes ownership when it answers the takeover, so
        // an acknowledgement can land behind the loss snapshot that expired the lease, and the reclaim
        // must still be the ownership the user asked for. Settling stays ownerless-only, so a session
        // another client owns by then is left alone either way.
        noteExpiredAttachment(droppedMode: reclaimingOwnership || isBusy ? .owner : .viewer)
        let lifecycle = viewerAttachmentLifecycle
        let clientID = remoteClient.id
        Task { [weak self] in
            guard let self, self.isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID), !self.isEndedState else { return }
            do { try await self.attachViewerForCurrentLifecycle() } catch {
                guard self.isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID), !self.isEndedState else { return }
                self.scheduleReconnect(after: self.shouldReconnectSilently ? Self.silentReconnectDelay : .seconds(1))
                return
            }
            guard self.isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return }
            // This client holds an attachment again, so the reclaim can be settled. A foreground evaluation
            // still pending owns this cycle's one ownership decision and settles the same intent itself,
            // so nothing is decided here in that window — the intent simply stands until it does.
            //
            // The ownerless test the rule applies reads the snapshot this client last applied, while the
            // takeover request itself is unconditional, so a client that takes ownership inside that
            // request's round trip is displaced by it. Closing that window means a takeover the daemon
            // applies only while the session is ownerless, which is a wire change; the window is one round
            // trip wide, and every automatic takeover the spec already allows to preempt carries the
            // identical one. Accepted.
            //
            // Settling is the whole of what this recovery still owes, and the takeover it may start
            // follows itself up (`retryReclaimTakeoverIfItFailedTransiently`), so there is nothing left to
            // await here.
            self.settleExpiredAttachmentReclaimIfPending(ownerClientID: self.activeOwnerClientID)
        }
    }

    /// Asks the daemon for a full frame after a delta failed to apply against the pipeline's baseline.
    /// The fetched payload re-enters through the same pipeline, so it cannot overtake a delta already
    /// queued behind it, and it is ordered there as an out-of-band response.
    ///
    /// Each read costs the daemon a unicast full-frame export, and a session that keeps producing
    /// unappliable payloads (a device-side restart window, say) asks for one per payload, so the reads
    /// are paced: an unthrottled retry loop floods the daemon without converging, and the stream's own
    /// recovery — the forced full-frame broadcast — needs room to land in between.
    ///
    /// The throttle paces requests; it never discards one. A `.state` read can answer with no render
    /// update at all — the session exports none while its capture holds nothing visible — and it stamps
    /// the throttle just the same, so the next resync can fall inside a window that repaired nothing.
    /// Dropping it there would leave a session that emits one delta and goes quiet showing a stale grid
    /// until some unrelated later event, so a suppressed request arms exactly one delayed retry at the
    /// window boundary instead.
    private func requestRenderUpdateResync(owedBy ordering: TerminalResyncOwedOrdering) {
        if let lastRenderUpdateResyncAt {
            let elapsed = Date().timeIntervalSince(lastRenderUpdateResyncAt)
            if elapsed < renderUpdateResyncInterval {
                scheduleTrailingRenderUpdateResync(after: renderUpdateResyncInterval - elapsed, owedBy: ordering)
                return
            }
        }
        // The open-throttle path owes the same guarantee as the throttled one: a resync read already in
        // flight was issued before this resync was owed, so it can answer with no render update and repair
        // nothing. Letting it stand in for this request would consume the request unsent, so arm the
        // trailing retry instead, exactly as a throttled request does.
        guard !isRenderUpdateResyncFetchInFlight else {
            scheduleTrailingRenderUpdateResync(after: renderUpdateResyncInterval, owedBy: ordering)
            return
        }
        sendRenderUpdateResyncFetch()
    }

    /// Arms the one delayed request a throttled resync is owed, and records the ordering that request has
    /// to be answered at. Coalesced: a second suppressed request while this is pending is already covered
    /// by the same timer, so it must not stack a competing one — it only raises the debt to whichever
    /// failure is later (`TerminalResyncOwedOrdering.merged`).
    ///
    /// Cancelled when a materialized frame covering the recorded ordering lands (`applyReducedState`),
    /// when the session ends, on stop, and when a revoked pairing tears the viewer down
    /// (`handleAuthenticationFailure`) — so a viewer the user has left, one whose pane is already
    /// repaired, or one the device no longer authenticates, never dials the device.
    private func scheduleTrailingRenderUpdateResync(after delay: TimeInterval, owedBy ordering: TerminalResyncOwedOrdering) {
        owedRenderUpdateResyncOrdering = owedRenderUpdateResyncOrdering?.merged(with: ordering) ?? ordering
        armTrailingRenderUpdateResync(after: delay)
    }

    /// The timer behind a request already recorded as owed.
    ///
    /// The request stays owed until a fetch genuinely starts. A resync read already in flight refuses this
    /// one, and that read was issued before this resync was owed, so treating the refusal as delivery is
    /// how the owed request would go missing. A retry that lands on one waits out another full window
    /// instead — no spin, the pacing is unchanged since nothing was sent, and the recorded ordering rides
    /// along untouched because the same debt is still outstanding.
    private func armTrailingRenderUpdateResync(after delay: TimeInterval) {
        guard pendingRenderUpdateResyncTask == nil else { return }
        pendingRenderUpdateResyncTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            pendingRenderUpdateResyncTask = nil
            guard !isRenderUpdateResyncFetchInFlight else {
                armTrailingRenderUpdateResync(after: renderUpdateResyncInterval)
                return
            }
            owedRenderUpdateResyncOrdering = nil
            sendRenderUpdateResyncFetch()
        }
    }

    private func cancelTrailingRenderUpdateResync() {
        pendingRenderUpdateResyncTask?.cancel()
        pendingRenderUpdateResyncTask = nil
        owedRenderUpdateResyncOrdering = nil
    }

    /// Stamps the throttle and sends the resync read. Both the stamp and the in-flight mark are set before
    /// the request is started, so a burst of failing payloads arriving in the same turn as this one sees
    /// the window already open rather than each sending a read of its own.
    private func sendRenderUpdateResyncFetch() {
        lastRenderUpdateResyncAt = Date()
        isRenderUpdateResyncFetchInFlight = true
        let lifecycle = viewerAttachmentLifecycle
        let clientID = remoteClient.id
        Task { [weak self] in
            guard let self else { return }
            await self.refreshLatestState(
                timeout: Self.inputRequestTimeout, ignoreTransientTimeout: true, reason: "render_update_resync", lifecycle: lifecycle,
                clientID: clientID)
            guard self.isCurrentStateRefresh(lifecycle: lifecycle, clientID: clientID) else { return }
            self.isRenderUpdateResyncFetchInFlight = false
        }
    }

    func setInputSurfaceReady(_ ready: Bool) {
        guard !isEndedState else {
            trace("host_input_readiness ready=\(ready ? 1 : 0) ignored_after_end")
            isInputSurfaceReady = false
            return
        }
        if ready {
            trace("host_input_readiness ready=1 accepts_input=\(acceptsInput ? 1 : 0)")
            isInputSurfaceReady = true
            handleOwnerInputSurfaceReady()
            return
        }
        guard !(isOwner && hasConfirmedOwnerInputReadiness && ownerRenderEpochState != nil && !isSessionUnavailable) else {
            trace("host_input_readiness ready=0 ignored_after_owner_ready")
            return
        }
        guard !(hasConfirmedOwnerInputReadiness && acceptsInput) else { return }
        guard !(shouldReconnectSilently && acceptsInput) else { return }
        trace("host_input_readiness ready=0 accepts_input=\(acceptsInput ? 1 : 0)")
        isInputSurfaceReady = false
    }

    private func handleOwnerInputSurfaceReady() {
        guard isOwner, let ownerRenderEpochState else { return }
        hasConfirmedOwnerInputReadiness = true
        if reportedOwnerReadyEpochID != ownerRenderEpochState.id {
            reportedOwnerReadyEpochID = ownerRenderEpochState.id
            logPerformanceEvent(name: "owner_first_input_ready", attributes: ["epoch_id": ownerRenderEpochState.id, "render_mode": renderMode])
        }
    }

    private func writeE2EEventIfNeeded(kind: String, detail: String?) {
        guard e2eConfig.isEnabled, e2eConfig.matches(sessionID: session.id) else { return }
        SpacesMobileE2EDumpWriter.appendEvent(
            .init(sessionID: session.id, kind: kind, detail: detail, emittedAt: ISO8601DateFormatter().string(from: Date())), config: e2eConfig)
    }

    private func logPerformanceEvent(name: String, elapsedMS: Int? = nil, count: Int? = nil, attributes: [String: String] = [:]) {
        SpacesDeviceTerminalPerformanceLogger.emit(
            .init(sessionID: session.id, source: "ios-viewer", name: name, elapsedMS: elapsedMS, count: count, attributes: attributes))
    }

    /// Emits `terminal_first_paint` for an open-hold release, or for the retained screen an open painted
    /// instead of arming a hold (`retained_frame`). The single place that builds the event's attribute
    /// set, so every path reports the same shape. `frame` is included only when a decoded update kind is
    /// known.
    ///
    /// Only `retained_frame`, `matching_frame` and `stored_frame` mean a frame painted, `retained_frame`
    /// from memory before any request went out. For the other reasons (`timeout`,
    /// `handshake_without_frame`, `not_owner`, `session_ended`) the event marks when the open wait ended
    /// and the view stopped holding: the preparing screen may stay up longer, or nothing may paint at all.
    /// The report keeps each reason in its own table, so those samples never mix into the paint numbers.
    /// Opens that never arm the hold (an already-ended session, Demo Mode) log no first paint: the
    /// baseline measures live sessions, and those opens have no network wait to time.
    private func logFirstPaint(holdReleasedBy: String, columns: Int?, rows: Int?, frame: String? = nil) {
        var attributes = ["columns": columns.map { String($0) } ?? "", "rows": rows.map { String($0) } ?? "", "hold_released_by": holdReleasedBy]
        if let frame { attributes["frame"] = frame }
        logPerformanceEvent(
            name: "terminal_first_paint", elapsedMS: DevicePerformanceLog.elapsedMS(sinceUptimeNanoseconds: openBeginUptimeNanoseconds),
            attributes: attributes)
    }

    private func trace(_ message: @autoclosure () -> String) { terminalViewerTrace(session.id, message()) }

    private func traceSize(columns: Int?, rows: Int?) -> String {
        guard let columns, let rows else { return "nil" }
        return "\(columns)x\(rows)"
    }

    private func traceOwnerID(_ snapshot: TerminalSessionAttachmentSnapshot?) -> String {
        snapshot?.attachments.first(where: { $0.mode == .owner && $0.detachedAt == nil })?.clientID ?? "nil"
    }

    private func sanitizedTraceDetail(_ value: String) -> String { value.replacingOccurrences(of: "\n", with: "\\n") }

    private static func sanitizedPerformanceDetail(_ value: String) -> String { value.replacingOccurrences(of: "\n", with: "\\n") }

    private static func traceDurationMilliseconds(_ duration: Duration) -> Int {
        let components = duration.components
        let seconds = components.seconds
        let attoseconds = components.attoseconds
        return Int(seconds * 1_000) + Int(attoseconds / 1_000_000_000_000_000)
    }

    private func beginOwnerRenderEpoch(from payload: GhosttyRemoteSessionStatePayload?) {
        guard let payload, isOwner else { return }
        guard let bootstrapSnapshot = payload.renderSnapshot else { return }
        reportedOwnerReadyEpochID = nil
        reportedOwnerNonblankEpochID = nil
        hasConfirmedOwnerInputReadiness = false
        let epochID = ownerRenderEpochID(for: payload)
        let ownerEpoch = payload.renderOwnerEpoch ?? 0
        ownerRenderEpochState = GhosttyRemoteTerminalOwnerEpoch(
            sessionID: session.id, id: epochID, ownerEpoch: ownerEpoch, bootstrapSnapshot: bootstrapSnapshot)
        // The live screen is up, so the retained one it replaced is no longer what the surface draws.
        clearRetainedScreenPaint()
        retainedScreens.retain(snapshot: bootstrapSnapshot, epochID: epochID, ownerEpoch: ownerEpoch, forSessionID: session.id)
        trace("owner_render_epoch_begin id=\(epochID) snapshot=1")
        logPerformanceEvent(
            name: "owner_bootstrap_state_received",
            attributes: [
                "epoch_id": epochID, "payload_reason": payload.reason, "snapshot_columns": String(bootstrapSnapshot.columns),
                "snapshot_rows": String(bootstrapSnapshot.rows),
            ])
        if isInputSurfaceReady { handleOwnerInputSurfaceReady() }
    }

    private func updateOwnerRenderSnapshot(from payload: GhosttyRemoteSessionStatePayload) {
        guard let ownerRenderEpochState, let snapshot = payload.renderSnapshot else { return }
        guard ownerRenderEpochState.bootstrapSnapshot != snapshot else { return }
        let ownerEpoch = payload.renderOwnerEpoch ?? ownerRenderEpochState.ownerEpoch
        self.ownerRenderEpochState = GhosttyRemoteTerminalOwnerEpoch(
            sessionID: ownerRenderEpochState.sessionID, id: ownerRenderEpochState.id, ownerEpoch: ownerEpoch, bootstrapSnapshot: snapshot)
        // Every owner screen this viewer draws is what a reopen of this session paints from, so the store
        // follows the surface rather than only its first frame.
        retainedScreens.retain(snapshot: snapshot, epochID: ownerRenderEpochState.id, ownerEpoch: ownerEpoch, forSessionID: session.id)
        trace("owner_render_snapshot_update id=\(ownerRenderEpochState.id) snapshot=1")
    }

    private static func hasVisibleRenderedContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in scalar != "\u{00A0}" && !CharacterSet.whitespacesAndNewlines.contains(scalar) }
    }

    private func ownerRenderEpochID(for payload: GhosttyRemoteSessionStatePayload) -> String {
        let runtimeColumns = payload.runtimeState?.columns ?? 0
        let runtimeRows = payload.runtimeState?.rows ?? 0
        let screenRevision = payload.screenStateRevision ?? 0
        let ownerEpoch = payload.renderOwnerEpoch ?? 0
        return "owner|\(ownerEpoch)|\(payload.emittedAt)|\(screenRevision)|\(runtimeColumns)x\(runtimeRows)"
    }

    private var currentOwnerEpoch: UInt64? { ownerRenderEpochState?.ownerEpoch ?? latestState?.renderOwnerEpoch }

    private func endedRenderID(for snapshot: GhosttyTerminalSnapshot) -> String {
        let screenRevision = latestState?.screenStateRevision ?? 0
        return "ended|\(screenRevision)|\(snapshot.columns)x\(snapshot.rows)|\(latestState?.emittedAt ?? "unknown")"
    }

    /// Applies one reduction output exactly as the pipeline's mailbox would, so the consumption rules —
    /// which payload's state is installed, whose resync request is honored, what a stopped model drops —
    /// can be asserted against a constructed output instead of against a reduce task's timing.
    func applyReducedStateForTesting(_ output: TerminalRemoteStateReductionOutput) {
        // Keeps `submittedStateCount` in step with the `appliedStateCount` bump `applyReducedState` makes
        // below, so an `applyLatestState` awaited later in the same test still resolves against a real
        // submission instead of resolving early because the counters drifted apart.
        submittedStateCount += UInt64(output.coalescedAwayCount) + 1
        stateSubmissionLifecycles[submittedStateCount] = viewerAttachmentLifecycle
        applyReducedState(output)
    }

    /// Injects an owner-interactive state so composer/input send sequencing can be exercised without a
    /// live subscribe stream (whose owner-bootstrap render update the unit tests cannot synthesize).
    /// Sets the same preconditions the real owner-bootstrap path establishes: this client owns the
    /// session, input readiness is confirmed, and an owner render epoch carries `ownerEpoch`.
    ///
    /// Submitted through `applyLatestState` rather than assigned to `latestState` directly, so the
    /// reduction pipeline's own chain is seeded with this payload. An unseeded chain has no
    /// `previousPayload` to merge the next real submission against, so that submission would replace
    /// this owner attachment outright instead of carrying it forward — silently dropping ownership out
    /// from under whatever the test does next, rather than raising anything a caller would notice.
    /// Mints the `connectedAt` an attach would carry, so a suite can pin the identity's uniqueness without
    /// a round trip per attach -- the mints that collide are the ones no round trip separates.
    func mintAttachmentConnectedAtForTesting() -> String { mintAttachmentConnectedAt() }

    func configureOwnerInteractiveForTesting(ownerEpoch: UInt64) async {
        // The daemon names this client by the attachment it holds now, so a stand-in for its snapshot has
        // to carry the identity the attach established rather than the model's own base record: a snapshot
        // naming any other one is a snapshot about an attachment this client no longer holds, which is
        // exactly what the evidence rule refuses.
        var connectedAt = remoteClient.connectedAt
        if case .resolved(let identity) = attachmentIdentity { connectedAt = identity }
        let ownerClient = TerminalClient(id: remoteClient.id, kind: remoteClient.kind, identity: remoteClient.identity, connectedAt: connectedAt)
        let ownerAttachment = TerminalAttachment(sessionID: session.id, clientID: remoteClient.id, mode: .owner, attachedAt: "2026-01-01T00:00:00Z")
        let runtime = TerminalSessionRuntimeState(
            sessionID: session.id, servicePID: 100, childPID: 200, state: .running, updatedAt: "2026-01-01T00:00:00Z")
        let payload = GhosttyRemoteSessionStatePayload(
            sessionID: session.id, reason: TerminalRemoteSessionStateReason.initial.rawValue, emittedAt: "2026-01-01T00:00:00Z",
            sessionStateRevision: nil, sessionStateFlags: nil, screenStateRevision: nil, runtimeState: runtime,
            attachmentSnapshot: TerminalSessionAttachmentSnapshot(clients: [ownerClient], attachments: [ownerAttachment]), title: session.title,
            workingDirectory: session.workingDirectory, outputByteCount: 0)
        await applyLatestState(payload, isOutOfBand: false)
        // A real apply that turns this client into the owner (`wasOwner` false going in) schedules the
        // live ownership-synchronization round trip the owner-bootstrap path always runs after taking
        // over — see the `scheduleOwnershipSynchronization()` call in `applyReducedState`. That round
        // trip needs a subscribe stream and daemon responses this helper does not set up, and while it
        // is pending, `phase` reads `.ownerSynchronizing` rather than `.ownerInteractive`, so
        // `acceptsInput` is false and every send silently no-ops. This helper's whole point is handing
        // the caller an owner that is already past that handshake, so the scheduled work is cancelled
        // immediately behind it rather than left to race whatever the test does next.
        ownershipSynchronizationTask?.cancel()
        ownershipSynchronizationTask = nil
        ownershipSyncState = .idle
        needsOwnershipSynchronizationAfterCurrentRun = false
        // The payload above carries no render update, so the apply above never sets an owner render
        // epoch on its own; that piece is still injected directly.
        let bootstrapSnapshot = GhosttyTerminalSnapshot(
            columns: 80, rows: 24, cursorColumn: 0, cursorRow: 0, cursorVisible: true, defaultForegroundRGB: 0xFFFF_FFFF, defaultBackgroundRGB: 0,
            cells: [])
        ownerRenderEpochState = GhosttyRemoteTerminalOwnerEpoch(
            sessionID: session.id, id: "owner|test", ownerEpoch: ownerEpoch, bootstrapSnapshot: bootstrapSnapshot)
        hasAttemptedAutomaticTakeover = true
        hasConfirmedOwnerInputReadiness = true
        isInputSurfaceReady = true
    }
}
