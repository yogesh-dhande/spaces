import AppKit
import CoreImage
import Foundation
import spacesclientcore
import spacesdeviceapi
import spacesdevicecore
import spacesterminalcore
import spacesterminalghostty
import spacesterminalui
import systembridge
import workspacecore

/// Reason carried into the offline load state when a remote overview stream closes without an
/// underlying transport error (a graceful server-side close), so the offline caption still has a
/// non-empty tooltip explaining why the device went offline.
private enum RemoteOverviewDisconnectError: LocalizedError {
    case streamClosed

    var errorDescription: String? {
        switch self {
        case .streamClosed: return "The connection to this device closed."
        }
    }
}

/// Per-remote-device bookkeeping for the overview pull/push pipeline, keyed by device ID in
/// `SidebarController.remoteOverviewSyncStates`. A device with no entry yet reads as this struct's
/// default state: never fetched, no pull in flight, both generation counters at 0 — the same
/// defaulting the four separate dictionaries/set this replaced gave a device on first contact.
private struct DeviceSyncState {
    /// Timestamp of the last successful overview fetch, so polls driven by local events don't
    /// re-request every remote's overview on every cycle.
    var lastFetchInstant: ContinuousClock.Instant?
    /// Whether an overview pull is currently in flight for this device, so nothing starts a second
    /// connection to a device that is still answering (or still timing out).
    var pullInFlight = false
    /// Counter stamped onto each pull, bumped whenever something moves the ground it was dialing
    /// on (a user retry, a network-path change, or a push or mutation response installing newer data);
    /// see `SidebarController.invalidateInFlightRemoteOverviewPulls`. Gates only a pull's *failure*: a
    /// failure that predates one of those tells us nothing (the ground moved before we heard back) and is
    /// discarded. A *success* is discarded only when something else actually installed something newer,
    /// gated separately by `overviewInstallGeneration`, since a success is otherwise the freshest answer
    /// regardless of what else moved.
    var pullGeneration = 0
    /// Bumped wherever this device's overview is installed from something other than a pull: a
    /// subscription push, or a mutation response this Mac applied. Both carry data at least as new as
    /// any pull already in flight, so a pull whose success lands after such an install is stale and is
    /// discarded instead of overwriting what is already showing; see
    /// `SidebarController.recordRemoteOverviewInstalledOutsidePull`.
    var overviewInstallGeneration = 0
}

/// Owns the left-hand project/workspace/device outline tree (an `NSOutlineView`) and
/// its state, plus the sidebar's data load/merge pipeline and the Alerts row chrome.
/// `AppKitController` holds a single instance and delegates sidebar interactions to it.
/// The controller reaches back into the host for shared selection/model state and
/// services via `host`.
@MainActor final class SidebarController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    unowned let host: AppKitController

    init(host: AppKitController) {
        self.host = host
        super.init()
        remoteOverviewSubscriptions = RemoteOverviewSubscriptionCoordinator(requestReconcile: { [weak self] in
            self?.refreshRemoteOverviewSubscriptions()
        })
        reloadCoordinator = SidebarReloadCoordinator<SidebarReloadPayload>(
            loadSnapshot: { [weak self] scope in
                // Captured before the (off-main) DB read below, at the moment this reload's data starts
                // being gathered: see `capturedLocalReloadEpoch`. `SidebarReloadCoordinator` runs at most
                // one load at a time and applies before starting the next, so a plain instance field
                // carries this safely from here to the apply site.
                self?.capturedLocalReloadEpoch = self?.host.panelCoordinator.paneReplacementEpoch ?? 0
                self?.capturedLocalOverviewInstallGeneration = self?.host.deviceModel.localOverviewInstallGeneration
                switch scope {
                case .terminalOverview:
                    let result =
                        if let override = self?.localOverviewLoadOverrideForTesting { await override() } else {
                            await AppKitController.localDeviceOverviewSnapshot()
                        }
                    return result.map(SidebarReloadPayload.terminalOverview)
                case .fullSnapshot:
                    let result =
                        if let override = self?.loadSnapshotOverrideForTesting { await override() } else {
                            await AppKitController.refreshedSidebarDataSnapshot()
                        }
                    return result.map(SidebarReloadPayload.fullSnapshot)
                }
            },
            applySnapshot: { [weak self] payload, forceRemoteRefresh, bypassesBackoff in
                switch payload {
                case .terminalOverview(let snapshot): self?.applyLocalDeviceSidebarSnapshot(snapshot, preserveDetailPane: true)
                case .fullSnapshot(let snapshot):
                    self?.applySidebarDataSnapshot(
                        snapshot, preserveDetailPane: true, forceRemoteRefresh: forceRemoteRefresh, bypassesBackoff: bypassesBackoff)
                }
            },
            handleFailure: { [weak self] error, failurePlaceholderMessage in
                guard let self else { return }
                if let failurePlaceholderMessage {
                    self.host.showError(error)
                    self.host.showPlaceholder(message: failurePlaceholderMessage)
                } else {
                    self.host.handleBackgroundRefreshFailure(error, source: "sidebar_reload")
                }
            })
    }

    typealias OutlineItem = AppKitController.OutlineItem
    typealias OutlineItemRef = AppKitController.OutlineItemRef
    typealias DeviceSection = AppKitController.DeviceSection
    typealias SidebarDeviceLoadState = AppKitController.SidebarDeviceLoadState
    typealias LocalDeviceSidebarSnapshot = AppKitController.LocalDeviceSidebarSnapshot
    typealias SidebarDataSnapshot = AppKitController.SidebarDataSnapshot
    typealias SidebarReloadPayload = AppKitController.SidebarReloadPayload
    typealias ReloadScope = SidebarReloadCoordinator<SidebarReloadPayload>.ReloadScope
    typealias AlertsGroup = AppKitController.AlertsGroup
    typealias SidebarArrowSelectionTarget = AppKitController.SidebarArrowSelectionTarget

    private var outlineItemRefCache: [String: OutlineItemRef] = [:]
    /// Memoized filtered+sorted visible workspaces per project. `visibleWorkspaces`
    /// is on the NSOutlineView data-source hot path (queried per row); caching keeps
    /// it from re-filtering and re-sorting on every query, and it is invalidated
    /// whenever `host.deviceModel.workspacesByProject` changes.
    private var visibleWorkspacesCache: [String: [WorkspaceSummary]] = [:]
    /// Memoized per-workspace runtime-target rows, on the same data-source hot path
    /// and invalidated together with `visibleWorkspacesCache` (every overview change
    /// reassigns `host.deviceModel.workspacesByProject`, which invalidates both).
    private var runtimeTargetItemsCache: [String: [SidebarRuntimeTargetItem]] = [:]
    /// Memoized project-id -> index into `host.deviceModel.projects`, on the same NSOutlineView
    /// data-source/cell hot path as `visibleWorkspacesCache`. Deliberately caches a *position*, not a
    /// `ProjectSummary` value: `updateProjectCollapsedStateInMemory` flips a project's `isCollapsed` by
    /// replacing `host.deviceModel.projects[index]` in place, without reassigning the array or going
    /// through the invalidation point below, so a cached value copy would go stale on exactly the change
    /// callers most need to see. A cached position stays correct through that mutation, because it
    /// changes a field, not the array's length or order. `nil` means "needs rebuilding";
    /// `rebuildFlatSidebarData` is the only place `host.deviceModel.projects` is reassigned wholesale,
    /// so setting this to `nil` there is exact.
    private var projectsByID: [String: Int]?
    /// Memoized device-id -> index into `host.deviceModel.deviceSections`, same hot path and same
    /// position-not-value reasoning as `projectsByID`: a section's fields (loadState, compatibility,
    /// overview, ...) are mutated in place at many call sites that never touch this cache. A cached
    /// position stays correct through those, because `host.deviceModel.deviceSections` only ever grows — an `insert(at: 0)` for
    /// the local device's first snapshot, or an `append` for a newly discovered remote — and each of
    /// those sites either reaches `rebuildFlatSidebarData` synchronously before anything reads a device
    /// row again, or (the local-insert site, whose same apply pass reads the inserted record for the
    /// silent-handoff check) clears this itself at the mutation. `nil` means "needs rebuilding".
    private var deviceSectionsByID: [String: Int]?
    /// Workspaces the user pinned open by an explicit mouse interaction — clicking the
    /// workspace row or expanding it with its disclosure chevron. A pinned workspace
    /// stays expanded even after the selection moves away, until the user collapses it
    /// with the chevron. Workspaces default to collapsed (empty set). Held in memory on
    /// this long-lived controller so the state survives sidebar refreshes without a
    /// database round trip (project collapse, by contrast, is a deliberate
    /// organizational choice persisted to `project_sidebar_state`).
    private var pinnedWorkspaceIDs: Set<String> = []
    /// The workspace expanded only because it is the current arrow-key selection, not
    /// because it was pinned. It collapses as soon as the selection moves off it. This
    /// makes keyboard navigation a lightweight preview while mouse clicks pin, matching
    /// "collapse when no longer selected, unless explicitly expanded by a click."
    private var transientlyExpandedWorkspaceID: String?
    /// The runtime target currently being renamed inline, if any. The row cell swaps
    /// its title for an editor while this matches (same pattern as the device rename).
    /// `purpose` is what Return does with the typed name: `.pin` pins the agent row under it instead of
    /// renaming, through the same editor so both read the same.
    private var renamingRuntimeTarget: (workspaceID: String, item: SidebarRuntimeTargetItem, purpose: RuntimeTargetNamePurpose)?

    private enum RuntimeTargetNamePurpose {
        case rename
        case pin
    }
    weak var renamingRuntimeTargetField: NSTextField?
    /// Per-remote-device overview pull/push bookkeeping: last successful fetch instant, whether a
    /// pull is in flight, and the two generation counters that gate a stale pull result. A device
    /// with no entry yet reads as `DeviceSyncState()`'s defaults; see that struct's field comments
    /// for what each part does.
    private var remoteOverviewSyncStates: [String: DeviceSyncState] = [:]
    /// Pacing for pulls that fail. The in-flight guard above bounds how many connections a failing
    /// device carries at once but not how often it is dialed, and only a successful pull stamps the
    /// freshness window; this is what keeps a device that fails fast from being re-dialed by every
    /// sidebar reload and watchdog tick.
    private let remoteOverviewPullBackoff = RemoteOverviewPullBackoff()
    /// Repeating reconciliation of device reachability while subscriptions are enabled; see
    /// `runDeviceReachabilityWatchdogTick`.
    private var deviceReachabilityWatchdogTimer: Timer?
    /// Detection for the one device that cannot report its own death: this Mac's daemon. Ticked by the
    /// watchdog while the local section claims to be loaded; see `LocalDaemonReachabilityProbe`.
    private let localDaemonReachabilityProbe = LocalDaemonReachabilityProbe()
    /// Immediate recovery when this Mac's own network path changes, rather than waiting out the
    /// watchdog tick and each device's backoff; see `handleNetworkPathChange`.
    private let deviceNetworkPathWatcher = DeviceNetworkPathWatcher()
    /// State of the live device-overview subscriptions, one per paired remote device. The remote
    /// daemon pushes a fresh overview on every database change, so remote sidebar state stays
    /// current without polling (remote state has no local event). This controller performs the
    /// connects, the stops, and the sidebar painting; the coordinator decides what each connect
    /// result and disconnect means.
    private var remoteOverviewSubscriptions: RemoteOverviewSubscriptionCoordinator<SpacesDeviceAPIOverviewStreamClient>!
    private var reloadCoordinator: SidebarReloadCoordinator<SidebarReloadPayload>!
    /// Stands in for the daemon read the launch load and every full reload perform, so a test can drive
    /// an apply with a snapshot of its own choosing and assert what the app does once it lands.
    var loadSnapshotOverrideForTesting: (@MainActor () async -> Result<SidebarDataSnapshot, any Error>)?
    /// Stands in for the narrow local-overview read used by terminal runtime signals.
    var localOverviewLoadOverrideForTesting: (@MainActor () async -> Result<LocalDeviceSidebarSnapshot, any Error>)?
    /// `PanelCoordinator.paneReplacementEpoch` as of the moment the in-flight local reload's `loadSnapshot`
    /// began gathering data. Read at apply time to tell a snapshot whose DB read predates a pane
    /// replacement from one that postdates it: see `PanelCoordinator.paneReplacementEpoch` and the guard
    /// around the retarget/prune block in `applySidebarDataSnapshot`.
    private var capturedLocalReloadEpoch = 0
    /// A local reload can read the database while a mutation response installs a newer overview on the
    /// main actor. The stale snapshot must not become the basis for destructive workspace recovery.
    private var capturedLocalOverviewInstallGeneration: Int?
    /// The strongest reload scope requested while the user is mid-edit; flushed at idle points so a
    /// deferred database or terminal-runtime change is not lost.
    private var pendingReloadScope: ReloadScope?
    /// A narrow terminal refresh cannot complete cold-start recovery because it intentionally carries
    /// no config or remote-device work. Until one full snapshot applies, terminal signals therefore
    /// retain full scope instead of leaving a successful local overview behind the launch placeholder.
    private var hasAppliedFullSidebarSnapshot = false
    /// The signed outline rows the next applied change is diffed against, and the baseline every
    /// wholesale rebuild refreshes. `nil` until the first apply, which therefore rebuilds everything.
    ///
    /// Stored rather than recomputed lazily at diff time because a device's section is mutated before
    /// the outline work runs — `applyRemoteDeviceSection` installs the new overview and only then
    /// rebuilds — so a "previous" snapshot taken at that point would already describe the new state and
    /// every diff would come back unchanged.
    private var lastOutlineRowSnapshot: [SidebarOutlineRow]?
    /// Set when `applySidebarDataChange` ran before the outline's data source was attached (issue
    /// #581) and consumed by `attachOutlineView`: the skipped apply installed model data, so a later
    /// refresh with an identical payload takes the unchanged path and would never paint it. The
    /// attach itself repaints instead of waiting for the next data change.
    private var needsApplyAfterOutlineAttach = false

    // Alerts sidebar row
    private var alertsRowView: NSView?
    private var alertsRowStack: NSStackView?
    private var alertsRowRail: NSView?
    private var alertsRowBadge: NSTextField?

    // Cycling sidebar row, pinned above the sidebar footer
    private var cycleModeRowView: NSView?
    private var cycleModeRowIcon: NSImageView?
    private var cycleModeRowModeLabel: NSTextField?
    private var cycleModeRowCountLabel: NSTextField?
    private var cycleModeRowHintLabel: NSTextField?

    // Automations sidebar row
    private var automationsRowContainer: NSView?
    private var automationsHeaderStack: NSStackView?
    private var automationsRowRail: NSView?
    private var automationsRowBadge: NSTextField?

    // Resources sidebar row
    private var resourcesHeaderStack: NSStackView?
    private var resourcesRowRail: NSView?
    private var portsHeaderStack: NSStackView?
    private var portsRowRail: NSView?

    // Prompts sidebar row
    private var promptsHeaderStack: NSStackView?
    private var promptsRowRail: NSView?
    private var promptsRowBadge: NSTextField?

    // Usage sidebar row
    private var usageHeaderStack: NSStackView?
    private var usageRowRail: NSView?
    // Sessions sidebar row
    private var sessionsHeaderStack: NSStackView?
    private var sessionsRowRail: NSView?
    /// Top-bar warning icon shown while another Spaces instance owns desktop control.
    private(set) weak var desktopControlStatusIcon: NSImageView?

    private static let placeholderProject = ProjectSummary(id: "", name: "", dir: "", isGitRepo: false, defaultBranch: nil)

    /// Leading indent applied to a git project's workspace rows (and their runtime-target rows) so
    /// they read as nested under the project header. A non-git project has no workspace level, so its
    /// runtime-target rows are not given this extra indent.
    private static let workspaceIndent: CGFloat = 16
    private static let runtimeTargetShortcutSlotWidth: CGFloat = 20

    /// The terminal session whose row is marked as the keystroke target. Sticky: set only by a terminal
    /// pane gaining focus (see `SidebarFocusMarker`), so focus moving elsewhere leaves it in place.
    private var focusMarkedSessionID: String?

    /// The focus intent the workspace panel is restored with for the selection change in flight. The
    /// outline's selection callback is the only door into `showWorkspaceDetail`, so a selection that must
    /// not take the caret (see `terminalGainedFocus`) says so here for the duration of its
    /// `selectWorkspace` call; every other selection restores with `.focus`.
    private var selectionFocusIntent: TerminalOpenFocusIntent = .focus

    private func isFocusMarked(_ item: SidebarRuntimeTargetItem) -> Bool {
        SidebarFocusMarker.marksRow(kind: item.kind, sessionID: item.sessionID, markedSessionID: focusMarkedSessionID)
    }

    /// Moves the marker to a terminal that just gained focus, then brings its workspace into view.
    ///
    /// Selection goes through `selectWorkspace`, the same path the app toggle takes when it selects the
    /// workspace of the pane focused before a summon: it neither asks about unsaved prompt edits (the
    /// draft stays for the return) nor takes keyboard focus from the terminal that was just focused.
    func terminalGainedFocus(sessionID: String) {
        let outcome = SidebarFocusMarker.outcome(
            previousMarkedSessionID: focusMarkedSessionID, focusedSessionID: sessionID, location: focusedRowLocation(sessionID: sessionID),
            selectedWorkspaceID: host.selectedWorkspaceID)
        let previousMarkedSessionID = focusMarkedSessionID
        focusMarkedSessionID = outcome.markedSessionID
        if let projectID = outcome.expandProjectID { toggleProjectExpanded(projectID: projectID) }
        if let workspaceID = outcome.selectWorkspaceID, let (_, workspace) = findWorkspace(id: workspaceID) {
            // The terminal that just gained focus may live in a panel window; restoring the selected
            // workspace's own panel with `.focus` would activate its pane once prepared and pull the
            // keyboard away from it.
            selectionFocusIntent = SidebarFocusMarker.selectionFocusIntent
            defer { selectionFocusIntent = .focus }
            selectWorkspace(workspace)
        }
        reloadRuntimeTargetRows(sessionIDs: Set([previousMarkedSessionID, focusMarkedSessionID].compactMap { $0 }))
    }

    private func focusedRowLocation(sessionID: String) -> SidebarFocusMarker.RowLocation? {
        guard let workspaceID = host.clientWorkspaceID(forTerminalSession: sessionID), let (project, workspace) = findWorkspace(id: workspaceID),
            SidebarVisibility.isVisibleWorkspace(workspace, inProject: project),
            let item = runtimeTargetItems(workspaceID: workspaceID).first(where: { $0.sessionID == sessionID })
        else { return nil }
        return SidebarFocusMarker.RowLocation(
            workspaceID: workspaceID, projectID: project.id, isProjectCollapsed: project.isCollapsed, kind: item.kind)
    }

    private func reloadRuntimeTargetRows(sessionIDs: Set<String>) {
        guard !sessionIDs.isEmpty else { return }
        var rows = IndexSet()
        for row in 0..<host.outlineView.numberOfRows {
            guard let ref = host.outlineView.item(atRow: row) as? OutlineItemRef, case .runtimeTarget(_, _, let item) = ref.item,
                let sessionID = item.sessionID, sessionIDs.contains(sessionID)
            else { continue }
            rows.insert(row)
        }
        guard !rows.isEmpty else { return }
        host.outlineView.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
    }

    func invalidateVisibleWorkspacesCache() {
        visibleWorkspacesCache.removeAll(keepingCapacity: true)
        runtimeTargetItemsCache.removeAll(keepingCapacity: true)
    }

    /// Wires the host's outline view to this controller as its delegate/data source
    /// and installs the row mouse-down and arrow-navigation callbacks.
    func attachOutlineView(_ outlineView: SidebarOutlineView) {
        outlineView.selectedWorkspaceHighlight = { [weak self, weak outlineView] in
            guard let self, let outlineView else { return nil }
            return self.selectedWorkspaceHighlight(in: outlineView)
        }
        outlineView.onRowMouseDown = { [weak self] row in
            guard let self, let ref = self.host.outlineView.item(atRow: row) as? OutlineItemRef else { return false }
            if case .project(let project) = ref.item {
                if project.isGitRepo {
                    // Git project rows are not selectable; a click just toggles their workspace list.
                    self.toggleProjectExpanded(projectID: project.id)
                    return true
                }
                // A non-git project row stands in for its single workspace, so it stays selectable — and
                // swallows the click while that workspace is marked as deleting, exactly as a workspace
                // row does: neither selecting nor expanding a project on its way out.
                guard self.projectRowState(project).isInteractive else { return true }
                // Also toggle its runtime-target list on click, matching how git project and workspace
                // rows respond to a row click; returning false lets normal row selection proceed.
                self.toggleProjectExpanded(projectID: project.id)
                return false
            }
            if case .runtimeTarget(_, let workspace, let item) = ref.item {
                // While this row's inline rename editor is up, let clicks reach the editor.
                if let renaming = self.renamingRuntimeTarget, renaming.workspaceID == workspace.id, renaming.item.key == item.key { return false }
                // Clicking into a workspace's targets is a mouse interaction with it, so keep it pinned open.
                self.pinWorkspaceOpen(workspace.id)
                if self.host.selectedWorkspaceID != workspace.id { self.selectWorkspace(workspace) }
                self.host.focusSidebarRuntimeTarget(workspaceID: workspace.id, key: item.key)
                return true
            }
            if case .workspace(_, let workspace) = ref.item {
                // A row marked as deleting swallows the click: it neither selects nor expands, so the
                // click cannot pin open a workspace that is being removed.
                guard self.workspaceRowState(workspace.id).isInteractive else { return true }
                // A mouse click on a workspace row is an explicit expand: pin it open so it stays
                // expanded after the selection moves away. Arrow-key navigation routes through
                // selectWorkspace without this handler and so expands the workspace only transiently.
                self.pinWorkspaceOpen(workspace.id)
                return false
            }
            return false
        }
        outlineView.onRowMenu = { [weak self] row in self?.menuForRow(row) }
        outlineView.delegate = self
        outlineView.dataSource = self
        // A data change that arrived before this attach installed model data without painting it
        // (issue #581); an identical later refresh takes the unchanged path and would never paint,
        // so the attach repaints what the skipped apply enumerated.
        if needsApplyAfterOutlineAttach {
            needsApplyAfterOutlineAttach = false
            applySidebarDataChange()
        }
    }

    func cancelSidebarReloadTask() { reloadCoordinator.cancelCurrentTask() }

    /// Reloads sidebar metadata after a database write, signaled by whichever
    /// process committed it (`IPCNotification.databaseDidChange`). Catches external
    /// CLI/daemon database edits that no other event-driven reload would observe.
    /// Driven by the writer, so there is no polling and no
    /// file-watch feedback loop from the app's own reads.
    func handleDatabaseDidChange() { requestOrDeferReload(scope: .fullSnapshot) }

    /// Refreshes only This Mac's overview after terminal runtime state changes outside the database.
    func handleTerminalOverviewDidChange() { requestOrDeferReload(scope: hasAppliedFullSidebarSnapshot ? .terminalOverview : .fullSnapshot) }

    private func requestOrDeferReload(scope: ReloadScope) {
        guard host.canReloadAfterBackgroundWorkspaceRefresh() else {
            pendingReloadScope = pendingReloadScope.map { ReloadScope.merged($0, scope) } ?? scope
            return
        }
        reloadCoordinator.request(scope: scope)
    }

    /// Flushes a signal-driven reload deferred while the user was mid-edit.
    func flushPendingDatabaseReloadIfNeeded() {
        guard let scope = pendingReloadScope, host.canReloadAfterBackgroundWorkspaceRefresh() else { return }
        pendingReloadScope = nil
        reloadCoordinator.request(scope: scope)
    }

    func canPreserveDetailPaneAfterSidebarReload() -> Bool {
        if host.projectForms.activeAddWorkspaceFormTag != nil || host.projectForms.activeAddProjectFormTag != nil { return true }
        if host.projectForms.projectSettingsProjectID != nil { return true }
        if host.workspaceSettingsWorkspaceID != nil { return true }
        if host.showingAlerts || host.showingSettings { return true }
        // Effective visibility, not mere existence: `findWorkspace` resolves hidden rows on purpose, but
        // a selection whose workspace or project was hidden by another client (arriving through an
        // overview refresh, never through the local hide path, which clears the selection itself) has no
        // sidebar row left, so preserving it would keep a detail pane open with nothing behind it.
        if let selectedWorkspaceID = host.selectedWorkspaceID {
            guard let (project, workspace) = findWorkspace(id: selectedWorkspaceID) else { return false }
            return SidebarVisibility.isVisibleWorkspace(workspace, inProject: project)
        }
        if let selectedProjectID = host.selectedProjectID {
            return host.deviceModel.projects.contains(where: { $0.id == selectedProjectID && !$0.isHidden })
        }
        if let blockDeviceID = host.visibleCompatibilityBlockDeviceID {
            return host.deviceCompatibility(forDeviceID: blockDeviceID)?.isCompatible == false
        }
        return false
    }

    func loadInitialSidebarData() async {
        host.logStartupProfile("sidebar_snapshot_requested")
        let result =
            if let override = loadSnapshotOverrideForTesting { await override() } else { await AppKitController.initialSidebarDataSnapshot() }
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let snapshot):
            host.logStartupProfile("sidebar_snapshot_received")
            applySidebarDataSnapshot(snapshot)
            // Alerts is where the app opens when the snapshot resolved no pane of its own — the launch
            // placeholder's spinner is what would otherwise be left on screen. This landing (here, or
            // deferred through `launchLandingOwed` when the initial load failed) is the only path that
            // navigates to Alerts without the user acting: the reconcile paths never do. A background
            // presentation on purpose: nothing has rendered an alerts pane yet, so the render cannot be
            // skipped as an unchanged repaint, and a landing that raced a New Project / New Workspace
            // form opened during loading must not dismiss it the way `.userNavigation` would.
            if host.detailPane == .none { host.alerts.showAlertsDetail() }
            host.logStartupProfile("sidebar_snapshot_applied")
            host.startBackgroundServicesIfNeeded()
        case .failure(let error):
            if host.handleDeferredSetupRequirementIfNeeded(error) { return }
            if host.showLocalDaemonCompatibilityBlockIfNeeded(error) {
                // The launch landed no pane here either. A withheld block (the staged-update remedy,
                // whose silent handoff is already in flight) leaves the launch loading placeholder in
                // the detail container with nothing on the handoff's reload path to replace it, so
                // that first successful reload owes the landing. A rendered block still wins: the owed
                // landing only fires on a `.none` pane.
                launchLandingOwed = true
                host.startBackgroundServicesIfNeeded()
                return
            }
            host.showError(error)
            host.showPlaceholder(message: "Spaces couldn't load workspace data.")
            // The error placeholder is launch content, not a pane the user chose, and the reconcile
            // paths deliberately never replace an unresolved `.none` pane — so the landing this launch
            // never performed is owed to the first successful reload, or the error text would outlive
            // the outage it reported.
            launchLandingOwed = true
            host.startBackgroundServicesIfNeeded()
        }
    }

    /// Whether the app still owes the user its launch landing because the initial snapshot failed: it
    /// rendered the load-error placeholder instead, or it hit a daemon incompatibility whose block was
    /// withheld and left the launch loading placeholder up. Consumed by the first successful snapshot
    /// apply.
    private var launchLandingOwed = false

    /// Performs the launch landing deferred by a failed initial load, once data has arrived. The pane
    /// check keeps the rule that reconciliation never navigates: if the user reached any pane in the
    /// meantime, the owed landing lapses rather than replacing what they chose.
    func performOwedLaunchLandingIfNeeded() {
        guard launchLandingOwed else { return }
        launchLandingOwed = false
        if host.detailPane == .none { host.alerts.showAlertsDetail() }
    }

    /// `bypassesBackoff` defaults to `forceRemoteRefresh` (nil means "same as forceRemoteRefresh"), so an
    /// existing caller asking for `forceRemoteRefresh: true` keeps clearing backoff the way it always
    /// has. Pass `false` explicitly for a forced refresh that must not clear any device's backoff — the
    /// remote workspace-setup progress poll, which needs live data on every tick but is not a user asking
    /// for a specific device again. See `startRemoteOverviewPull`.
    func requestSidebarReload(failurePlaceholderMessage: String? = nil, forceRemoteRefresh: Bool = false, bypassesBackoff: Bool? = nil) {
        reloadCoordinator.request(
            scope: .fullSnapshot, failurePlaceholderMessage: failurePlaceholderMessage, forceRemoteRefresh: forceRemoteRefresh,
            bypassesBackoff: bypassesBackoff)
    }

    /// Requests a reload and returns once the snapshot it starts has been applied, for a caller whose
    /// lookup missed against the snapshot on screen (a focus or open request arriving before the reload
    /// carrying a just-started process or a just-created workspace).
    ///
    /// While the user is mid-edit, `handleDatabaseDidChange` holds reloads back until the edit ends, and
    /// this must not park the caller behind it: it returns immediately in that state, leaving the caller
    /// to re-resolve against the snapshot it already had.
    ///
    /// Accepted limitation: the run this awaits is the local device's snapshot load. A remote device's
    /// rows arrive through its own overview push stream instead, which this wait does not cover, so a
    /// retry for a remote target resolves against whatever that stream has delivered by the time the wait
    /// returns rather than against a guaranteed-fresh remote snapshot.
    func reloadAwaitingFreshSnapshot() async {
        guard host.canReloadAfterBackgroundWorkspaceRefresh() else { return }
        await reloadCoordinator.requestAndAwaitNextRun()
    }

    func drainSidebarRefreshForTesting() async { await reloadCoordinator.drainCurrentReloadForTesting() }

    func applySidebarDataSnapshot(
        _ snapshot: SidebarDataSnapshot, preserveDetailPane: Bool = false, forceRemoteRefresh: Bool = false, bypassesBackoff: Bool = false
    ) {
        host.logStartupProfile("apply_snapshot_start")
        host.deviceModel.configCache = snapshot.config
        host.shortcuts.loadShortcutSpecs()
        applyLocalDeviceSidebarSnapshot(snapshot.local, preserveDetailPane: preserveDetailPane)
        performOwedLaunchLandingIfNeeded()
        loadRemoteDeviceSections(forceRefresh: forceRemoteRefresh, bypassesBackoff: bypassesBackoff)
        hasAppliedFullSidebarSnapshot = true
    }

    func applyLocalDeviceSidebarSnapshot(_ snapshot: LocalDeviceSidebarSnapshot, preserveDetailPane: Bool = false) {
        if let capturedGeneration = capturedLocalOverviewInstallGeneration, capturedGeneration != host.deviceModel.localOverviewInstallGeneration {
            DeviceLinkTrace.log(
                deviceID: snapshot.localDeviceID, event: "local_snapshot_superseded",
                detail: "captured_generation=\(capturedGeneration) current_generation=\(host.deviceModel.localOverviewInstallGeneration)")
            capturedLocalOverviewInstallGeneration = nil
            return
        }
        capturedLocalOverviewInstallGeneration = nil
        host.deviceModel.localOverviewInstallGeneration += 1
        let shouldPreserveDetailPane = preserveDetailPane && canPreserveDetailPaneAfterSidebarReload()
        host.commandPalette.invalidateCommandPaletteCache()
        // Update the local device's section in place and keep already-loaded remote
        // sections, so a periodic refresh never makes remote devices vanish and
        // reload. Skip the full outline reload entirely when the local overview is
        // unchanged, so background polls don't collapse expanded projects.
        // Include the daemon status/compatibility in the unchanged check: when only those change (a
        // restart resolving a block, or an update-pending state clearing), the caption must still
        // reload or it keeps showing stale Resolve/update-pending UI.
        let previousLocalSection = host.deviceModel.deviceSections.first(where: { $0.deviceID == snapshot.localDeviceID })
        // An unreachable local daemon renders as offline (red caption), exactly like a remote device that
        // fails to load; otherwise the device is loaded. Fold loadState into the unchanged check so a
        // loaded→offline transition still reloads the caption even when both overviews are empty.
        let localLoadState = AppKitController.localDeviceLoadState(offlineMessage: snapshot.localOfflineMessage)
        if case .offline(let reason) = localLoadState, previousLocalSection?.loadState != localLoadState {
            DeviceLinkTrace.log(deviceID: snapshot.localDeviceID, event: "section_offline", detail: "reason=\(reason)")
        }
        // A loaded local section means the daemon answered this snapshot, so tell the probe the daemon
        // is back and re-arm detection. The reload a lost-contact report triggers runs through
        // `TerminalService.ensureRunning`, which restarts a dead daemon — the probe never sees that
        // recovery as an answering ping, and without this the next death of a crash-looping daemon
        // would be swallowed as a verdict it already reported, leaving the section falsely loaded with
        // nothing left to request the reload that restarts it.
        if localLoadState == .loaded { localDaemonReachabilityProbe.noteLocalSectionLoadedFromSnapshot() }
        // An unreachable local daemon answers with the offline placeholder overview, which carries no
        // rows. Keep this Mac's last known rows and overview for the whole outage — the contract
        // `applyRemoteDeviceSection`'s failure branch keeps for a remote device — so the subtree stays
        // browsable instead of vanishing and reappearing on a daemon blip. Retaining the runtime map
        // also keeps the browser-session teardown diff below from reading the outage as every workspace
        // stopping, and `localSnapshotAuthorizesPanePrune` already refuses to prune panes against the
        // placeholder.
        let retainedContent = localLoadState.isOffline ? previousLocalSection : nil
        let localSection = DeviceSection(
            deviceID: snapshot.localDeviceID, deviceName: snapshot.localDeviceName, isLocal: true, loadState: localLoadState,
            device: snapshot.localPairedDevice, projects: retainedContent?.projects ?? snapshot.projects,
            workspacesByProject: retainedContent?.workspacesByProject ?? snapshot.workspacesByProject,
            workspaceRuntimeStatusByID: retainedContent?.workspaceRuntimeStatusByID ?? snapshot.workspaceRuntimeStatusByID,
            alertsGroups: retainedContent?.alertsGroups ?? snapshot.alertsGroups, overview: retainedContent?.overview ?? snapshot.localDeviceOverview,
            daemonStatus: snapshot.localDaemonStatus, compatibility: snapshot.localCompatibility)
        // Compare against the section actually being installed, not the raw snapshot: an outage installs
        // the retained rows, so comparing with the placeholder would reload the outline on every poll of
        // a daemon that stays down and collapse the user's expanded projects each time.
        let localOutlineUnchanged =
            previousLocalSection?.overview == localSection.overview && previousLocalSection?.compatibility == localSection.compatibility
            && previousLocalSection?.daemonStatus == localSection.daemonStatus && previousLocalSection?.loadState == localSection.loadState
        if let localIndex = host.deviceModel.deviceSections.firstIndex(where: { $0.deviceID == snapshot.localDeviceID }) {
            // Whole-struct assignment bypasses `overview`'s `didSet`, so the install generation is carried
            // over explicitly — otherwise it would reset to zero here on every local refresh and a deferred
            // workspace delete would never observe fresh evidence for the local device. `retainedContent`
            // is exactly the offline case where this re-renders the cached overview without the daemon
            // having answered; every other rebuild is carrying a freshly read one, identical payload or not.
            host.deviceModel.deviceSections[localIndex] = localSection.adoptingOverviewInstallGeneration(
                from: previousLocalSection, carriesFreshInstall: retainedContent == nil)
        } else {
            host.deviceModel.deviceSections.insert(localSection, at: 0)
            // The insert shifts every remote section's position, and the handoff check on the next
            // line reads the just-inserted local record through `deviceSection(id:)` — before this
            // apply reaches `rebuildFlatSidebarData`, whose invalidation would come too late for it.
            deviceSectionsByID = nil
        }
        host.daemonUpdate.maybeRequestSilentDaemonHandoff(deviceID: snapshot.localDeviceID, status: snapshot.localDaemonStatus)
        // The local daemon can start reporting a restorable record while the app is running: it crashed
        // and came back, and derived one from the sessions it stranded. The offer is put up as a sheet
        // here rather than waiting for the next launch.
        host.sessionRestore.maybePresentOfferSheet()
        host.deviceModel.localDeviceID = snapshot.localDeviceID
        host.deviceModel.localDeviceName = snapshot.localDeviceName
        host.deviceModel.localPairedDevice = snapshot.localPairedDevice
        // If the local block was showing, reconcile it against the fresh verdict/status: drop it if the
        // daemon is now compatible, re-render it if the remedy changed (e.g. a staged update appeared),
        // otherwise leave it (canPreserveDetailPaneAfterSidebarReload was evaluated against the stale
        // pre-reload verdict).
        host.daemonUpdate.reconcileCompatibilityBlock(deviceID: snapshot.localDeviceID)
        // Authoritative local overview: close any open local pane whose session the local daemon no
        // longer retains (its product row was removed by the CLI or another paired client), so the pane
        // cannot outlive the local daemon's transcript garbage-collection. The keep-set is the daemon's
        // own published retention rule (`overview.retainedTerminalSessionIDs`), so an ended session held
        // by any product row — including a `runtime_targets` row after its shell exits — stays open for
        // scrollback. Prune only when the local overview is authoritative — reachable (loaded, not
        // offline) and wire-compatible. An offline or wire-incompatible local daemon carries an empty
        // placeholder overview (mirroring the remote path's `load.overview == nil` branch), and absence
        // of a real overview is never evidence a session's product row was removed.
        if AppKitController.localSnapshotAuthorizesPanePrune(loadState: localLoadState, compatibility: snapshot.localCompatibility) {
            host.removeCodePaneRecoveryStateForDeletedWorkspaces(
                deviceID: snapshot.localDeviceID, liveWorkspaceIDs: Set(snapshot.localDeviceOverview.workspaces.map(\.id)),
                previousWorkspaceIDs: Set(previousLocalSection?.overview?.workspaces.map(\.id) ?? []))
            // Hand over the panes whose runtime target merely swapped sessions before pruning could close
            // them: a start or restart replaces the session a row names, and the predecessor is exactly
            // what the keep-set below no longer retains. Runs unconditionally, even against a snapshot
            // whose DB read predates a later pane claim: `capturedLocalReloadEpoch` is compared below
            // BEFORE this call (the retarget itself bumps the epoch when it claims a pane, so comparing
            // after would wrongly treat a fresh, non-stale snapshot as stale). A stale overview diffed
            // against the newer installed rows can only produce reversed pairings, which
            // `TerminalSessionReplacementDiff`'s createdAt gate drops, and `retargetPaneForReplacement`
            // no-ops when the replacement already has a pane, so retargeting from stale data is safe.
            // Skipping it here instead would permanently lose a pairing this snapshot was the only
            // carrier of: the next apply's previous overview already contains the replacement, so the
            // pairing could never be recovered and the predecessor's pane would be pruned outright.
            let epochWasFreshBeforeRetarget = capturedLocalReloadEpoch == host.panelCoordinator.paneReplacementEpoch
            host.retargetReplacedTerminalPanes(
                previousOverview: previousLocalSection?.overview, overview: snapshot.localDeviceOverview, deviceID: snapshot.localDeviceID)
            // Pruning, unlike the retarget above, is skipped when this snapshot's DB read predates a pane
            // replacement: its keep-set was built before the replacement, so it cannot name the
            // replacement session, and pruning against it would close the pane that was just claimed. The
            // restart activity that bumped the epoch also queues a fresh reload (its own DB write), and
            // that reload prunes normally once it applies, so a skipped prune self-heals.
            if epochWasFreshBeforeRetarget {
                host.panelCoordinator.pruneOpenPanes(
                    deviceID: snapshot.localDeviceID,
                    catalogSessionIDs: OpenPanePruning.referencedTerminalSessionIDs(overview: snapshot.localDeviceOverview))
            }
            // Unlike the terminal prune above, this runs unconditionally (not gated on
            // `epochWasFreshBeforeRetarget`): a code pane has no session for a pane-replacement race to
            // protect, so workspace liveness here is unrelated to terminal-session epoch/replacement
            // concerns. Gating this too would mean a workspace deletion arriving while the epoch is
            // stale skips the prune, and it never gets retried — the next identical overview
            // early-returns above before pruning could run again, unlike the terminal prune's
            // self-heal (a fresher overview follows the epoch-bumping activity). The keep-set is
            // `OpenPanePruning.editorEligibleWorkspaceIDs` of this just-installed authoritative overview,
            // which no pane-replacement race can invalidate.
            if let orphan = host.panelCoordinator.pruneOpenCodePanes(
                deviceID: snapshot.localDeviceID, liveWorkspaceIDs: OpenPanePruning.editorEligibleWorkspaceIDs(overview: snapshot.localDeviceOverview)
            ) {
                host.resolveOrphanedGlobalEditorPane(excluding: orphan.workspaceID)
            }
            // Same just-installed overview carries this device's agent rows too, so a code pane's
            // assigned-agent dropdown stays current with whatever just spawned/exited.
            host.panelCoordinator.updateCodePaneAgents(deviceID: snapshot.localDeviceID, hosting: host)
        }
        // Diff against the runtime map actually installed, not the raw snapshot. An unreachable local
        // daemon answers with the offline placeholder, whose empty map reads as every running workspace
        // having stopped — which would close the user's browser tabs for all of them on a daemon blip.
        // The installed map is the retained one during an outage, so nothing appears to transition.
        tearDownBrowserSessionsForStoppedOrDeletedWorkspaces(
            previous: previousLocalSection?.workspaceRuntimeStatusByID ?? [:], current: localSection.workspaceRuntimeStatusByID,
            previousOverview: previousLocalSection?.overview)
        // Terminal panes close on an externally initiated stop via session pruning above (their sessions
        // leave the overview's keep-set); a code pane has no session, so this same run-state transition is
        // its only close signal. Deliberately outside the `epochWasFreshBeforeRetarget` gate above, same as
        // the browser teardown just above: a run-state transition is unrelated to pane replacement.
        //
        // The signal is the observed transition, never the stopped state itself, because a code pane may be
        // legitimately opened on a workspace that is already stopped (its working tree is still there to
        // review). A restart is never a transition, because the daemon keeps the workspace marked running
        // through it (#799). One limit of transition-observation is accepted rather than patched with state
        // checks: a stop completed while this app was not running is never observed, so a persisted pane
        // restores alongside its stopped-but-existing workspace (see `PanelLayoutEngine.prunedLayout`).
        if let previousLocalSection {
            host.panelCoordinator.closeCodePanes(
                deviceID: snapshot.localDeviceID,
                workspaceIDs: Set(
                    Self.workspaceIDsTransitionedToNotRunning(
                        previous: previousLocalSection.workspaceRuntimeStatusByID, current: localSection.workspaceRuntimeStatusByID)))
        }
        if localOutlineUnchanged {
            // The merge still has to run for its side effects — the focused pane's bell is consumed here,
            // and global panel titles are refreshed here — but an unchanged local overview cannot have
            // changed a row, so nothing is signed or repainted.
            rebuildFlatSidebarData()
        } else {
            applySidebarDataChange()
        }
        host.logStartupProfile("apply_snapshot_outline_ready")
        if !shouldPreserveDetailPane {
            host.refreshSelection()
            host.logStartupProfile("apply_snapshot_selection_ready")
        } else if !canPreserveDetailPaneAfterSidebarReload() {
            // The preserve verdict was computed against the pre-reload data; this reload removed what the
            // detail pane was preserving — e.g. the local daemon went offline and its selected workspace
            // vanished. Reconcile the pane instead of leaving stale workspace detail/actions visible.
            // Whether the pane actually comes down is `refreshSelection`'s call: a daemon that went
            // offline takes its rows with it for the outage, which is not the same as the workspace
            // being gone, and the pane stays for the terminal in it.
            host.refreshSelection()
            host.logStartupProfile("apply_snapshot_selection_reconciled_ready")
        } else if AppKitController.shouldRefreshVisibleWorkspaceDetail(
            selectedWorkspaceID: host.selectedWorkspaceID, showingAlerts: host.showingAlerts, showingSettings: host.showingSettings,
            workspaceExists: host.selectedWorkspaceID.flatMap { findWorkspace(id: $0) } != nil, mainWindowIsFocused: host.window?.isKeyWindow == true,
            commandPaletteIsVisible: host.commandPalette.commandPalettePanel?.isVisible == true)
        {
            host.refreshSelection()
            host.logStartupProfile("apply_snapshot_selection_preserved_ready")
        } else if let previousLoadState = previousLocalSection?.loadState,
            AppKitController.shouldRebuildWorkspaceDetailForDeviceLoadStateChange(
                visibleDetailWorkspaceDeviceID: host.visibleWorkspaceDetailDeviceID(), deviceID: snapshot.localDeviceID,
                previousLoadState: previousLoadState, newLoadState: localLoadState)
        {
            // This Mac's daemon crossed into or out of being actionable while its workspace detail was
            // retained, so that pane's daemon-backed controls no longer match what the device can do.
            // `shouldRefreshVisibleWorkspaceDetail` above only covers a focused main window; a daemon
            // that drops or returns while the user is in another app must still reconcile the controls
            // they come back to. Gated on the transition, so the poll of a daemon that stays down —
            // which repeats every refresh interval — rebuilds nothing.
            host.refreshSelection()
        }
        updateAlertsSidebarBadge()
        host.logStartupProfile("apply_snapshot_alerts_badge_ready", details: "group_count=\(host.deviceModel.alertsGroups.count)")
        if host.showingAlerts { host.alerts.showAlertsDetail() }
        host.reopenPersistedPanelWindowsIfPossible()
    }

    /// Closes this Mac's browser-session tabs for workspaces, on this Mac or a paired device, that the
    /// owning daemon now reports as stopped or that dropped out of the runtime map entirely (stopped, then
    /// deleted). A section's overview is the only channel through which the GUI learns about a stop or
    /// delete made outside it (the CLI, MCP, the Device API, or another client), so without this diff such
    /// a workspace would leave its tracked Chrome tabs and `browser_session_window_ids` rows alive (#800).
    /// A stop made in this GUI also closes the tabs eagerly; the close is idempotent, so seeing that stop
    /// here closes nothing more.
    private func tearDownBrowserSessionsForStoppedOrDeletedWorkspaces(
        previous: [String: WorkspaceRuntimeStatus], current: [String: WorkspaceRuntimeStatus], previousOverview: SpacesDeviceOverviewPayload?
    ) {
        for workspaceID in Self.workspaceIDsForBrowserSessionTeardown(previous: previous, current: current) {
            host.browserSessions.closeLocalBrowserSessionWindows(
                workspaceID: workspaceID,
                configuredBrowserSessionTargetURLs: BrowserSessionCoordinator.browserSessionTargetURLs(
                    workspaceID: workspaceID, overview: previousOverview))
        }
    }

    /// Workspace ids that were running in `previous` but are no longer running in `current` — either
    /// reported stopped or absent entirely (deleted out of the runtime map). Pure so the
    /// transition contract can be unit-tested without Chrome or the client store.
    nonisolated static func workspaceIDsTransitionedToNotRunning(
        previous: [String: WorkspaceRuntimeStatus], current: [String: WorkspaceRuntimeStatus]
    ) -> [String] {
        previous.compactMap { workspaceID, previousStatus in
            previousStatus.lifecycleState == .running && current[workspaceID]?.lifecycleState != .running ? workspaceID : nil
        }
    }

    /// Workspace ids the browser-session teardown must sweep: every id `workspaceIDsTransitionedToNotRunning`
    /// reports, union every id present in `previous` but absent from `current`. The union is needed because
    /// a workspace already stopped when this app was not running, then deleted later, never satisfies the
    /// transitioned-to-not-running check (its `previous` status was never `.running`) but still leaves
    /// tracked tabs nothing else will ever close: a hidden workspace stays in the overview with `isHidden`,
    /// so absence here means deleted, not merely hidden.
    nonisolated static func workspaceIDsForBrowserSessionTeardown(
        previous: [String: WorkspaceRuntimeStatus], current: [String: WorkspaceRuntimeStatus]
    ) -> Set<String> {
        Set(workspaceIDsTransitionedToNotRunning(previous: previous, current: current)).union(previous.keys.filter { current[$0] == nil })
    }

    /// Adds a section for every paired remote device and fetches each one's overview
    /// independently so a slow or unreachable device never blocks the sidebar.
    /// A reachable remote device's loaded overview plus its frozen-core handshake result.
    struct RemoteDeviceLoad: Sendable {
        /// `nil` when the device is reachable but wire-incompatible (no decodable overview).
        let overview: SpacesDeviceOverview?
        let daemonStatus: TerminalServiceDaemonStatus?
        let compatibility: SpacesWireCompatibility?
    }

    /// `forceRefresh` and `bypassesBackoff` are independent: see `startRemoteOverviewPull` for what each
    /// controls. `SidebarReloadCoordinator.request` is the single place that decides one from the other
    /// for callers that do not say.
    func loadRemoteDeviceSections(forceRefresh: Bool = false, bypassesBackoff: Bool = false) {
        let remotes = host.macPairedDevices()
        var sectionsChanged = false
        for record in remotes {
            guard let index = host.deviceModel.deviceSections.firstIndex(where: { $0.deviceID == record.id }) else {
                host.deviceModel.deviceSections.append(
                    DeviceSection(deviceID: record.id, deviceName: record.name, isLocal: false, loadState: .loading, device: record))
                sectionsChanged = true
                continue
            }
            guard host.deviceModel.deviceSections[index].deviceName != record.name else { continue }
            host.deviceModel.deviceSections[index].deviceName = record.name
            // The automation alerts group is titled with the device's name when it is built, so it is
            // rebuilt from the retained overview rather than waiting for the next overview delivery.
            if let overview = host.deviceModel.deviceSections[index].overview {
                host.deviceModel.deviceSections[index].alertsGroups = AlertsController.buildOverviewAlertsGroups(
                    from: overview, deviceID: record.id, deviceName: record.name)
            }
            sectionsChanged = true
        }
        if sectionsChanged { applySidebarDataChange() }
        let clientApp = SpacesDeviceClient.macOSClientApp(appVersion: AppVersion.short)
        let now = ContinuousClock.now
        let freshnessWindow = Duration.seconds(PollingConstants.remoteOverviewFreshnessInterval)
        var updatedReconnectSection = false
        var rebuildWorkspaceDetail = false
        for record in remotes {
            guard AppKitController.pairedDeviceHasRequiredCredentials(device: record) else {
                if let index = host.deviceModel.deviceSections.firstIndex(where: { $0.deviceID == record.id }) {
                    let previousLoadState = host.deviceModel.deviceSections[index].loadState
                    let newLoadState = SidebarDeviceLoadState.offline("Reconnect required")
                    // This is a load-state transition like any other, so it owes the same detail-pane
                    // reconciliation `applyRemoteDeviceSection` does: a retained selected workspace under
                    // this device keeps footer/setup controls that were built enabled, and every action on
                    // them is refused from here on. Both this and the outline reload are gated on an actual
                    // change, because a device that stays credential-less is re-derived on every sidebar
                    // load and rebuilding then would repeatedly throw away scroll position and focus.
                    if previousLoadState != newLoadState {
                        updatedReconnectSection = true
                        rebuildWorkspaceDetail =
                            rebuildWorkspaceDetail
                            || AppKitController.shouldRebuildWorkspaceDetailForDeviceLoadStateChange(
                                visibleDetailWorkspaceDeviceID: host.visibleWorkspaceDetailDeviceID(), deviceID: record.id,
                                previousLoadState: previousLoadState, newLoadState: newLoadState)
                        host.deviceModel.deviceSections[index].loadState = newLoadState
                    }
                    host.deviceModel.deviceSections[index].device = record
                }
                continue
            }
            // A snapshot can be applied far more often than the metadata cadence
            // (process monitor, worktree discovery, event-driven reloads). Skip
            // devices fetched within the freshness window so local activity doesn't
            // spam remote overview requests; a freshly paired device has no recorded
            // instant and refreshes immediately. Forced reloads (explicit refresh,
            // mutations that expect fresh remote data) bypass the gate.
            if !forceRefresh, let last = remoteOverviewSyncStates[record.id]?.lastFetchInstant, now - last < freshnessWindow { continue }
            // `bypassesBackoff` is independent of `forceRefresh`: a forced reload bypasses the freshness
            // gate for every device regardless of who asked (there is no per-device freshness cost to
            // that), but only a caller that actually asked for this device — the Reload command, or a
            // mutation whose response the user is waiting on — also clears its failure backoff. An
            // ambient poll that forces freshness without asking for any specific device (the remote
            // workspace-setup progress timer) passes `bypassesBackoff: false` and leaves every device's
            // backoff alone.
            startRemoteOverviewPull(record: record, clientApp: clientApp, bypassesBackoff: bypassesBackoff)
        }
        if updatedReconnectSection {
            applySidebarDataChange()
            updateAlertsSidebarBadge()
            if rebuildWorkspaceDetail { host.refreshSelection() }
        }
        refreshRemoteOverviewSubscriptions()
    }

    /// Starts one overview pull for `record` and applies its result to that device's sidebar section.
    /// The single pull implementation, shared by the freshness-gated path above and the watchdog's
    /// forced refresh of a device that is currently offline.
    ///
    /// `bypassesBackoff` clears the device's failure backoff, distinct from bypassing the freshness
    /// window (the caller's `forceRefresh`): freshness only paces how often a healthy device is
    /// re-fetched, while the backoff paces how often a *failing* device is redialed at all, and clearing
    /// it is only correct for an explicitly requested pull — the per-device Retry, the Reload command, or
    /// a mutation whose fresh remote data the user is waiting on. Asking for a device outright is a
    /// stronger signal than the schedule its run of failures grew, so those paths clear the backoff
    /// instead of waiting it out. An ambient poll that forces freshness without the user asking for any
    /// specific device — the remote workspace-setup progress timer, which needs live data on every tick
    /// for the whole duration of a remote setup — must bypass freshness only: clearing the backoff there
    /// would redial every unrelated offline device on the same fast cadence, defeating the backoff's
    /// whole point.
    private func startRemoteOverviewPull(record: SpacesPairedDeviceRecord, clientApp: SpacesDeviceClientApp, bypassesBackoff: Bool) {
        if bypassesBackoff {
            remoteOverviewPullBackoff.clear(deviceID: record.id)
        } else if !remoteOverviewPullBackoff.allowsAttempt(deviceID: record.id) {
            return
        }
        // Only a successful pull stamps the freshness window, so a device that keeps failing carries no
        // stamp to throttle it; the backoff above is what paces its attempts. This guard is what keeps a
        // burst of sidebar reloads — or a watchdog tick landing while a previous connect is still timing
        // out — from stacking connections on it.
        var syncState = remoteOverviewSyncStates[record.id, default: DeviceSyncState()]
        guard !syncState.pullInFlight else { return }
        syncState.pullInFlight = true
        let generation = syncState.pullGeneration
        let overviewInstallGenerationAtStart = syncState.overviewInstallGeneration
        remoteOverviewSyncStates[record.id] = syncState
        // Captured at pull start, the moment this attempt's eventual data begins going stale relative to
        // any pane replacement that lands while it is in flight; see `PanelCoordinator.paneReplacementEpoch`.
        let capturedEpoch = host.panelCoordinator.paneReplacementEpoch
        Task { @MainActor [weak self] in
            let result: Result<RemoteDeviceLoad, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    // Read compatibility from the overview's inline frozen-core status: a compatible
                    // remote costs one round-trip, and only an incompatible/too-old daemon falls back
                    // to the standalone handshake — which stays decodable when the overview would not,
                    // so the device is presented as blocked (no overview) rather than offline.
                    let resolution = try SpacesDeviceClient.resolveOverview(context: DeviceRequestContext(device: record, clientApp: clientApp))
                    return .success(
                        RemoteDeviceLoad(
                            overview: resolution.overview, daemonStatus: resolution.daemonStatus, compatibility: resolution.compatibility))
                } catch { return .failure(error) }
            }.value
            guard let self else { return }
            self.remoteOverviewSyncStates[record.id]?.pullInFlight = false
            // Stamp only a fetch that produced data. A failed pull left nothing fresh to protect, so
            // letting it hold the window would suppress the next 30 s of attempts and keep the device
            // parked in offline for no reason; it arms the backoff instead, which paces the retries
            // without freezing the device's state for a fixed window.
            switch result {
            case .success:
                self.remoteOverviewSyncStates[record.id, default: DeviceSyncState()].lastFetchInstant = ContinuousClock.now
                // A success is a fresh read of the device and applies unless something else actually
                // installed newer data while this pull was in flight. A retry or network-path change moves
                // the ground but installs no data of its own, so it must not discard a success on its own;
                // see `DeviceSyncState.overviewInstallGeneration`.
                guard
                    Self.pullSuccessStillFreshest(
                        overviewInstallGeneration: overviewInstallGenerationAtStart,
                        currentOverviewInstallGeneration: self.remoteOverviewSyncStates[record.id]?.overviewInstallGeneration ?? 0)
                else {
                    // A subscription push or a mutation response already applied a newer overview while
                    // this pull was in flight. Applying this snapshot now would retarget/prune the sidebar's
                    // open panes against data older than what is already showing, which can close a pane
                    // that the newer overview just retargeted to a replacement session, because the
                    // replacement does not exist in this stale snapshot.
                    DeviceLinkTrace.log(deviceID: record.id, event: "pull_success_superseded")
                    self.settleSupersededPullSuccess(deviceID: record.id)
                    return
                }
            case .failure:
                guard
                    Self.pullFailureStillDescribesDevice(
                        pullGeneration: generation, currentGeneration: self.remoteOverviewSyncStates[record.id]?.pullGeneration ?? 0)
                else {
                    DeviceLinkTrace.log(deviceID: record.id, event: "pull_failure_superseded")
                    return
                }
                let delay = self.remoteOverviewPullBackoff.recordFailure(deviceID: record.id)
                DeviceLinkTrace.log(deviceID: record.id, event: "pull_backoff_armed", detail: "delay_ms=\(Self.milliseconds(delay))")
            }
            self.applyRemoteDeviceSection(deviceID: record.id, result: result, epoch: capturedEpoch)
        }
    }

    /// Retires whatever pull is currently in flight for `deviceID`, so its eventual *failure* can no
    /// longer report the device offline on stale grounds. Called wherever the ground the in-flight attempt
    /// was dialing on has moved: this Mac's network path changed, the user asked for the device again, or
    /// this device's overview was just installed from outside the pull (see
    /// `recordRemoteOverviewInstalledOutsidePull`).
    ///
    /// Deliberately does not gate a pull's *success*: a retry or network-path change moves the ground but
    /// installs no data of its own, so an in-flight pull's success is still the freshest answer for the
    /// device and must apply. Only an install of newer data can make a success stale, which
    /// `DeviceSyncState.overviewInstallGeneration` tracks separately.
    ///
    /// The in-flight attempt is deliberately not cancelled or replaced. Its connect is a blocking dial
    /// inside a detached task, and letting a second one start alongside it is exactly the connection
    /// stacking `DeviceSyncState.pullInFlight` exists to prevent; what replaces it is the subscription
    /// (already open, in the push case) reopened in the other cases, with the watchdog's next tick behind
    /// that.
    private func invalidateInFlightRemoteOverviewPulls(deviceID: String) {
        remoteOverviewSyncStates[deviceID, default: DeviceSyncState()].pullGeneration += 1
    }

    /// Called wherever this device's overview is installed from something other than a pull: a
    /// subscription push (`onOverview`), or a mutation response `AppKitController.applyDeviceOverview`
    /// applied for a remote device. Both retire any pull mid-flight (so its eventual failure cannot report
    /// the device offline on stale grounds) and bump `overviewInstallGeneration` (so its eventual success,
    /// if captured before this call, is judged stale and discarded instead of rolling the section back).
    func recordRemoteOverviewInstalledOutsidePull(deviceID: String) {
        invalidateInFlightRemoteOverviewPulls(deviceID: deviceID)
        remoteOverviewSyncStates[deviceID, default: DeviceSyncState()].overviewInstallGeneration += 1
    }

    /// Test seam for `recordRemoteOverviewInstalledOutsidePull`'s effect on `pullSuccessStillFreshest`'s
    /// gate, since `DeviceSyncState` itself is private to this file.
    func overviewInstallGenerationForTesting(deviceID: String) -> Int { remoteOverviewSyncStates[deviceID]?.overviewInstallGeneration ?? 0 }

    /// Whether a completed pull's *failure* still describes the device, or belongs to an attempt
    /// invalidated after it started by a retry or a network-path change.
    ///
    /// A pull that started before the network path changed is dialing an address that was reachable on
    /// the old network, and its failure arrives seconds later, by which time the reopened subscription may
    /// already have published a healthy overview over the new one. Letting that failure through flips a
    /// working device to offline and parks it there until the watchdog's next tick. A retry invalidates for
    /// the same reason: the user asked for the device again, so a failure of the attempt that predates
    /// their click is not the answer to it.
    ///
    /// Not used for a pull's success; see `pullSuccessStillFreshest`. Pure so the rule is directly
    /// testable.
    nonisolated static func pullFailureStillDescribesDevice(pullGeneration: Int, currentGeneration: Int) -> Bool {
        pullGeneration >= currentGeneration
    }

    /// Whether a completed pull's *success* is still the freshest answer for the device, or was made stale
    /// by an install from outside the pull (a subscription push, or a mutation response) that applied newer
    /// data while the pull was in flight.
    ///
    /// Unlike a failure, a success is discarded only on evidence that something newer actually landed — a
    /// retry or network-path change alone does not disqualify it, because neither installs data of its
    /// own; the pull remains the freshest read of the device until such an install proves otherwise.
    /// Applying a stale success would overwrite newer data with an older snapshot and re-run retarget/prune
    /// against it, closing a pane the newer overview just retargeted to a replacement session, because the
    /// replacement does not exist in the stale snapshot. A superseded success is dropped before it reaches
    /// that path; see `settleSupersededPullSuccess` for the minimal cleanup it still performs. Pure so the
    /// rule is directly testable.
    nonisolated static func pullSuccessStillFreshest(overviewInstallGeneration: Int, currentOverviewInstallGeneration: Int) -> Bool {
        overviewInstallGeneration >= currentOverviewInstallGeneration
    }

    /// What a superseded pull's success still owes the sidebar: nothing about its data (that is stale by
    /// definition, see `pullSuccessStillFreshest`), but a section that is still showing "loading…" must not
    /// be left there — a subscription push already applied newer data while this pull was in flight, so
    /// flipping the state here without touching the section's data cannot strand the user on stale content.
    private func settleSupersededPullSuccess(deviceID: String) {
        guard let index = host.deviceModel.deviceSections.firstIndex(where: { $0.deviceID == deviceID }) else { return }
        guard host.deviceModel.deviceSections[index].loadState == .loading else { return }
        host.deviceModel.deviceSections[index].loadState = .loaded
        applySidebarDataChange()
    }

    /// Enables and opens live overview subscriptions for paired remote devices, and arms the
    /// reachability watchdog. Called when background services start; the pull above still gives
    /// immediate population, while the subscription delivers subsequent changes by push.
    func startRemoteOverviewSubscriptions() {
        remoteOverviewSubscriptions.enable()
        refreshRemoteOverviewSubscriptions()
        startDeviceReachabilityWatchdog()
        deviceNetworkPathWatcher.start { [weak self] in self?.handleNetworkPathChange() }
    }

    private func startDeviceReachabilityWatchdog() {
        deviceReachabilityWatchdogTimer?.invalidate()
        let timer = Timer(timeInterval: PollingConstants.deviceReachabilityWatchdogInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.runDeviceReachabilityWatchdogTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        deviceReachabilityWatchdogTimer = timer
    }

    /// Whether a pull that reports a device as reachable-but-blocked has to rebuild the outline. The
    /// watchdog re-pulls a blocked device on every tick, so the steady case — the same verdict on an
    /// already-blocked section that has already had its rows cleared — must touch nothing, or the user
    /// would lose scroll position and project expansion every 15s while they read the block. Pure so the
    /// rule is directly testable.
    nonisolated static func blockedSectionRebuildsOutline(wasLoaded: Bool, statusUnchanged: Bool, hadOverview: Bool) -> Bool {
        !wasLoaded || !statusUnchanged || hadOverview
    }

    /// Whether a remote section is re-pulled on a watchdog tick.
    ///
    /// Any section that is not loaded is re-probed: offline, and equally a section left at "loading…" by
    /// an attempt whose result never arrived. A section only returns to loaded when an overview arrives,
    /// so this pull is the only way back for a device whose stream is healthy but silent.
    ///
    /// A blocked device is pulled as well, even though its section is loaded. It is deliberately loaded —
    /// reachable, just unusable — and its subscription is parked, so nothing else would ever touch it: it
    /// would keep offering Resolve long after the machine was powered off, and a daemon updated on that
    /// machine would stay blocked in the app until the user reloaded. The pull answers both, since it is
    /// what reads the verdict in the first place: it fails once the device stops answering (offline, with
    /// a Reconnect action), and it reports a compatible daemon once one is running, which clears the block
    /// and puts the device back in the subscription's desired set.
    ///
    /// A healthy loaded device is left alone — its stream is what keeps it current, and dialing every
    /// paired remote every 15s to learn nothing is exactly the cost this rule exists to avoid.
    /// Pure so the rule is directly testable.
    nonisolated static func watchdogShouldPullSection(loadState: SidebarDeviceLoadState, compatibility: SpacesWireCompatibility?) -> Bool {
        loadState != .loaded || compatibility?.isCompatible == false
    }

    /// One reconciliation pass over device reachability. Everything that brings a device back —
    /// a disconnect callback firing, an overview arriving on a stream, the local snapshot succeeding —
    /// is a single event that can simply not happen: a stream can be reconnected yet never deliver
    /// (the remote daemon could not build an overview when it accepted the subscription, and pushes
    /// only on its next database change), and an offline local daemon has nothing that re-probes it.
    /// Re-running the invariant on a timer makes recovery something the sidebar converges to rather
    /// than something one event has to deliver.
    private func runDeviceReachabilityWatchdogTick() {
        refreshRemoteOverviewSubscriptions()
        let clientApp = SpacesDeviceClient.macOSClientApp(appVersion: AppVersion.short)
        for record in host.macPairedDevices() where AppKitController.pairedDeviceHasRequiredCredentials(device: record) {
            // Pulling here deliberately skips the freshness gate `loadRemoteDeviceSections` applies: an
            // eligible section either holds no data worth protecting or holds a verdict that is exactly
            // what this tick exists to re-check. The pull's own failure backoff still paces a device that
            // has stopped answering.
            guard let section = host.deviceModel.deviceSections.first(where: { $0.deviceID == record.id }),
                Self.watchdogShouldPullSection(loadState: section.loadState, compatibility: section.compatibility)
            else { continue }
            DeviceLinkTrace.log(deviceID: record.id, event: "watchdog_pull")
            startRemoteOverviewPull(record: record, clientApp: clientApp, bypassesBackoff: false)
        }
        // The local device has no stream to drop and no retry of its own. A local section already known
        // to be offline re-runs the snapshot that bootstraps and reads the local daemon — the same path
        // the Reload command uses. One that still claims to be loaded has to be checked against the
        // daemon before there is anything to recover from.
        guard let localSection = host.deviceModel.deviceSections.first(where: { $0.isLocal }) else { return }
        guard localSection.loadState == .loaded else {
            DeviceLinkTrace.log(deviceID: localSection.deviceID, event: "watchdog_local_reload")
            requestSidebarReload()
            return
        }
        probeLocalDaemonReachability(deviceID: localSection.deviceID)
    }

    /// This Mac's network path changed: it left a network, joined one, woke, or Tailscale came up or
    /// went down. Everything any resolver learned about where its device is — the address it proved, and
    /// the ones its stream found dead — was learned on the path that just went away, so all of it is
    /// dropped and every paired remote is attempted again right now.
    ///
    /// Without this the recovery is real but slow: an offline device waits out the backoff its failures
    /// grew (up to a minute), and a device still reading as loaded sits on a stream whose path is dead
    /// until TCP keepalive kills it about ninety seconds later. Joining the office Wi-Fi should bring
    /// the Mac's devices back in the time one connect takes, not in the time a schedule tuned for a
    /// device that is genuinely down takes.
    ///
    /// Every attempt here is made out of the parts that already exist: the Reconnect button's flow for an
    /// offline device, and the watchdog's pull plus the same coordinator subscription reset for one that
    /// still looks healthy. This contributes the trigger, not a second reconnect mechanism.
    private func handleNetworkPathChange() {
        SpacesDeviceEndpointRegistry.resetAllForNetworkChange()
        let clientApp = SpacesDeviceClient.macOSClientApp(appVersion: AppVersion.short)
        for record in host.macPairedDevices() where AppKitController.pairedDeviceHasRequiredCredentials(device: record) {
            guard let section = host.deviceModel.deviceSections.first(where: { $0.deviceID == record.id }) else { continue }
            DeviceLinkTrace.log(deviceID: record.id, event: "network_path_changed")
            // Anything already dialing was dialing the old network, so its answer is retired before this
            // pass starts attempts of its own.
            invalidateInFlightRemoteOverviewPulls(deviceID: record.id)
            if section.loadState.isOffline {
                retryDeviceConnection(deviceID: record.id)
            } else {
                // A loaded device is not told it is retrying: its rows are still the device's last word
                // and the pull may well confirm them, so flipping the section to "loading…" on every
                // network change would flicker the sidebar for nothing. The pull bypasses the backoff
                // because the schedule was grown by failures on a network this Mac has now left.
                //
                // Its subscription is dropped and reopened all the same. A loaded device's stream is a
                // long-lived socket on the path that just went away: it carries no application heartbeat,
                // so nothing on it fails until TCP keepalive gives up about ninety seconds later, and
                // until then the device looks healthy while every pushed change is stranded. Reopening
                // goes through the same coordinator entry point the Reconnect button uses, so the
                // reconcile below dials it through the resolver whose cached winner was just cleared.
                remoteOverviewSubscriptions.resetForUserRetry(deviceID: record.id)?.stop()
                startRemoteOverviewPull(record: record, clientApp: clientApp, bypassesBackoff: true)
            }
        }
        // Terminal-state streams are deliberately left to their own recovery. Their reconnect is armed by
        // an observed disconnect, and a socket stranded on a dead path has not produced one yet; there is
        // no entry point that re-dials a live stream without first tearing it down, and tearing one down
        // raises the pane's dropped-connection banner on a terminal the user may be reading. Their backoff
        // floors at 500 ms, so once keepalive does fail the socket they recover on their own in well under
        // a second, over the addresses this pass has already re-proven for the device.
        //
        // Reopens every subscription reset above, plus any the new path makes possible: a device whose
        // subscribe is waiting out a retry, or one the pull above is about to bring back.
        // `retryDeviceConnection` already reconciles for the offline devices it handled.
        refreshRemoteOverviewSubscriptions()
    }

    /// Checks that a local section claiming to be loaded is still backed by a live daemon, and reloads
    /// when it is not.
    ///
    /// Nothing else can contradict that claim: the section only becomes `.offline` through a snapshot,
    /// snapshots run on `IPCNotification.databaseDidChange`, and a dead daemon commits nothing — so
    /// without this the section stays `.loaded` forever and the recovery branch above, gated on the
    /// section *not* being loaded, never runs. Reloading unconditionally instead would rebuild the whole
    /// sidebar every tick on a perfectly healthy Mac, so the tick pays a liveness ping (see
    /// `LocalDaemonReachabilityProbe`) and asks for the reload only when the ping contradicts the
    /// section. The probe is skipped entirely once the section is offline, where the branch above is
    /// already reloading on every tick.
    private func probeLocalDaemonReachability(deviceID: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch await self.localDaemonReachabilityProbe.run() {
            case .noChange: break
            case .lostContact(let error):
                DeviceLinkTrace.log(deviceID: deviceID, event: "local_probe_unreachable", detail: "error=\(String(describing: error))")
                self.requestSidebarReload()
            case .regainedContact: DeviceLinkTrace.log(deviceID: deviceID, event: "local_probe_reachable")
            }
        }
    }

    /// The remote devices that should hold a live overview subscription, out of the credentialed paired
    /// remotes.
    ///
    /// A device the sidebar knows is wire-incompatible is parked: its daemon speaks a different protocol,
    /// so the overview it pushes cannot decode and the stream dies as soon as it delivers one. Reopening
    /// it on the retry backoff buys nothing but another disconnect every few seconds. Its pull is what
    /// describes such a device — the pull falls back to the frozen-core handshake and reads the verdict
    /// from there — and a pull reporting a compatible daemon puts the device back in this set, so the
    /// next reconcile reopens its subscription with no separate recovery path.
    ///
    /// Only a verdict parks a device. One with no section yet, and one that is merely offline (the
    /// offline transition drops the verdict), both stay wanted: the subscription is how they recover.
    /// Pure so the rule is directly testable.
    nonisolated static func overviewSubscriptionDesiredIDs(credentialedRemoteIDs: [String], sections: [DeviceSection]) -> Set<String> {
        let incompatibleIDs = Set(sections.filter { $0.compatibility?.isCompatible == false }.map(\.deviceID))
        return Set(credentialedRemoteIDs).subtracting(incompatibleIDs)
    }

    /// Reconciles open subscriptions to the set of credentialed paired remotes:
    /// drops gone devices and opens one per newly present device.
    func refreshRemoteOverviewSubscriptions() {
        guard remoteOverviewSubscriptions.isEnabled else { return }
        let remotes = host.macPairedDevices().filter { AppKitController.pairedDeviceHasRequiredCredentials(device: $0) }
        let desiredIDs = Self.overviewSubscriptionDesiredIDs(credentialedRemoteIDs: remotes.map(\.id), sections: host.deviceModel.deviceSections)
        let outcome = remoteOverviewSubscriptions.reconcile(desiredIDs: desiredIDs)
        for removal in outcome.removed {
            removal.client.stop()
            host.browserSessions.stopRemoteBrowserForwards(deviceID: removal.deviceID)
            host.ports.stopForwards(deviceID: removal.deviceID)
        }
        guard !outcome.devicesToOpen.isEmpty else { return }
        let clientApp = SpacesDeviceClient.macOSClientApp(appVersion: AppVersion.short)
        for record in remotes {
            guard let attempt = outcome.devicesToOpen[record.id] else { continue }
            openRemoteOverviewSubscription(record: record, attempt: attempt, clientApp: clientApp)
        }
    }

    /// Opens one subscription attempt. `attempt` is the coordinator's id for it and rides in both stream
    /// callbacks, so a stopped stream's disconnect is never mistaken for the state of the attempt that
    /// replaced it (a user retry stops the old client and connects again in the same turn). `onOverview`
    /// checks the same id against `isCurrentAttempt` before applying its data: a receive-loop line can
    /// already be mid-flight past a `stop()` call, so a payload from an attempt already superseded can
    /// still arrive after the replacement's own payload landed; the daemon pushes only on change, so an
    /// unguarded stale payload would sit there indefinitely instead of self-correcting on the next push.
    private func openRemoteOverviewSubscription(record: SpacesPairedDeviceRecord, attempt: Int, clientApp: SpacesDeviceClientApp) {
        let deviceID = record.id
        // Build the stream callbacks with a single weak capture so the detached
        // connect task below captures only Sendable values (not `self`).
        let onOverview: @Sendable (SpacesDeviceOverview) -> Void = { [weak self] overview in
            // A pushed overview comes from a reachable, decodable daemon; read its inline
            // frozen-core status so the compatibility verdict rides along, the same way the
            // polling `resolveOverview` path derives it.
            let daemonStatus = overview.overview.daemonStatus
            let compatibility = SpacesWireCompatibility.evaluate(daemonStatus: daemonStatus)
            // The main queue, not a `Task`, because it is strictly FIFO and is the main actor's executor:
            // separate `Task { @MainActor in ... }`s created from the stream's single receive thread are
            // not guaranteed to run on the main actor in creation order on every runtime this app
            // supports, and a reordered disconnect or overview would apply out of receive order. Both
            // callbacks hop the same way so a disconnect can never overtake the overview before it.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard self.remoteOverviewSubscriptions.isCurrentAttempt(deviceID: deviceID, attempt: attempt) else { return }
                    self.remoteOverviewSubscriptions.noteOverviewDelivered(deviceID: deviceID, attempt: attempt)
                    // Captured as the first thing this hop does, not before the hop is scheduled:
                    // `paneReplacementEpoch` lives on the main-actor `PanelCoordinator`, and `onOverview` itself
                    // runs off-main (a stream callback), so there is no way to read it before hopping onto the
                    // main actor. Nothing else can run on the main actor between the hop starting and this line,
                    // since the main queue runs one enqueued block to completion before the next.
                    // Accepted residual: a push whose stream delivery lags a whole pull round trip (the daemon
                    // sent it before answering the pull, but it arrives here after the pull's newer overview
                    // applied and retargeted a pane) captures the post-retarget epoch and still prunes. No
                    // client-side capture point can order data across two connections; closing this fully
                    // needs a daemon-stamped overview revision, and the lag it requires is far outside normal
                    // delivery behavior.
                    let capturedEpoch = self.host.panelCoordinator.paneReplacementEpoch
                    // A push is always the newer answer for this device: retire whatever pull is mid-flight so
                    // its eventual failure cannot report this device offline on stale grounds, and record that
                    // this push is about to apply data newer than any pull success already in flight.
                    self.recordRemoteOverviewInstalledOutsidePull(deviceID: deviceID)
                    self.applyRemoteDeviceSection(
                        deviceID: deviceID,
                        result: .success(RemoteDeviceLoad(overview: overview, daemonStatus: daemonStatus, compatibility: compatibility)),
                        epoch: capturedEpoch)
                }
            }
        }
        let onDisconnect: @Sendable ((any Error)?) -> Void = { [weak self] error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handleRemoteOverviewDisconnected(deviceID: deviceID, attempt: attempt, error: error) }
            }
        }
        DeviceLinkTrace.log(deviceID: deviceID, event: "subscribe_attempt")
        Task { @MainActor [weak self] in
            // Resolving credentials and connecting block, so do it off the main actor.
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<SpacesDeviceAPIOverviewStreamClient, Error> in
                do {
                    return .success(
                        try SpacesDeviceClient.subscribeOverview(
                            context: DeviceRequestContext(device: record, clientApp: clientApp), onOverview: onOverview, onDisconnect: onDisconnect))
                } catch { return .failure(error) }
            }.value
            let client: SpacesDeviceAPIOverviewStreamClient?
            switch outcome {
            case .success(let connected): client = connected
            case .failure(let error):
                client = nil
                DeviceLinkTrace.log(deviceID: deviceID, event: "subscribe_failed", detail: "error=\(String(describing: error))")
            }
            guard let self else {
                client?.stop()
                return
            }
            // The connect can fail (remote offline at launch or still unreachable on a retry) and the
            // stream it opens can drop before this result lands; the coordinator arms the delayed retry
            // for both, so the remote section recovers on its own rather than staying stale until an
            // unrelated sidebar reload.
            switch self.remoteOverviewSubscriptions.applyConnectResult(deviceID: deviceID, attempt: attempt, client: client) {
            case .keep: DeviceLinkTrace.log(deviceID: deviceID, event: "subscribe_connected")
            // The sidebar already treats every failed connect and every dropped stream as recoverable
            // by its armed retry, so a superseded attempt's discard and the current attempt's own
            // connect failure need the same handling here: just stop the client.
            case .discard, .connectFailed: client?.stop()
            case .discardDisconnected(let error):
                client?.stop()
                self.markRemoteOverviewSectionOffline(deviceID: deviceID, error: error)
            }
            self.traceArmedRetry(deviceID: deviceID)
        }
    }

    private func handleRemoteOverviewDisconnected(deviceID: String, attempt: Int, error: (any Error)?) {
        switch remoteOverviewSubscriptions.applyDisconnect(deviceID: deviceID, attempt: attempt, error: error) {
        case .ignore: break
        case .recordedWhileOpening:
            // The wedge race: the stream dropped before the connect that opened it handed its client
            // back. Traced because the connect result that lands afterwards is discarded silently, so
            // without this the device's failure leaves no evidence of which path it took.
            DeviceLinkTrace.log(deviceID: deviceID, event: "disconnect_during_connect", detail: "error=\(String(describing: error))")
        case .markOffline(let client):
            DeviceLinkTrace.log(deviceID: deviceID, event: "stream_disconnected", detail: "error=\(String(describing: error))")
            client.stop()
            markRemoteOverviewSectionOffline(deviceID: deviceID, error: error)
            traceArmedRetry(deviceID: deviceID)
        }
    }

    /// Traces the retry the coordinator armed for this device, if it armed one. The backoff decides when
    /// an unreachable device is next attempted and is otherwise entirely invisible.
    private func traceArmedRetry(deviceID: String) {
        guard let delay = remoteOverviewSubscriptions.armedRetryDelay(deviceID: deviceID) else { return }
        DeviceLinkTrace.log(deviceID: deviceID, event: "retry_armed", detail: "delay_ms=\(Self.milliseconds(delay))")
    }

    private static func milliseconds(_ delay: Duration) -> Int64 {
        delay.components.seconds * 1000 + delay.components.attoseconds / 1_000_000_000_000_000
    }

    /// Whether a dropped overview stream is evidence that the device it belonged to went away.
    ///
    /// A stream to a wire-incompatible daemon dies by design — the overview it pushes cannot decode —
    /// so its disconnect only restates the protocol gap the pull already reported. Letting it run the
    /// offline transition would wipe that verdict, and the two paths then alternate: the header flips
    /// between "Resolve" and "Reconnect" and the compatibility block is pulled out of the detail pane
    /// every time the verdict goes away. The pull, not the disconnect, describes such a device, and a
    /// pull that fails is never filtered here, so a genuine outage still reports one.
    /// Pure so the rule is directly testable.
    nonisolated static func streamDisconnectReportsAnOutage(compatibility: SpacesWireCompatibility?) -> Bool { compatibility?.isCompatible != false }

    /// A stream that dropped means the remote daemon or network went away. With no periodic remote
    /// refresh to fall back on, transition the section to offline now — the same way a failed pull
    /// does — so the sidebar shows the offline caption instead of stale projects/alerts. A graceful
    /// stream close carries no error, so fall back to a descriptive reason for the offline tooltip.
    ///
    /// The single chokepoint for both disconnect paths: a live stream dropping, and a stream that died
    /// before the connect that opened it handed its client back.
    private func markRemoteOverviewSectionOffline(deviceID: String, error: (any Error)?) {
        guard Self.streamDisconnectReportsAnOutage(compatibility: host.deviceCompatibility(forDeviceID: deviceID)) else {
            DeviceLinkTrace.log(deviceID: deviceID, event: "stream_disconnect_ignored_incompatible")
            return
        }
        // A failure carries no overview, so it never reaches the retarget/prune block that the epoch
        // guards; the current epoch is passed only because the parameter is shared with the success path.
        applyRemoteDeviceSection(
            deviceID: deviceID, result: .failure(error ?? RemoteOverviewDisconnectError.streamClosed),
            epoch: host.panelCoordinator.paneReplacementEpoch)
    }

    /// What a failed load must do to a device section that is already painted.
    enum OfflineSectionUpdate: Equatable {
        /// The device was not offline yet: run the full offline transition — take the reason, drop the
        /// compatibility verdict it was last reachable with, and rebuild the outline so its rows repaint
        /// as unreachable.
        case transition
        /// Already offline for a different reason: take the newer reason and rebuild that device's row
        /// alone, which is where the offline caption's tooltip comes from.
        case repaintReason
        /// Already offline for the same reason — every watchdog probe of a device that stays down. There
        /// is nothing new to tell the user, so nothing is touched.
        case unchanged
    }

    /// Pure so the "an offline device's reason stays current, but an unchanged failure never rebuilds
    /// the outline" rule is directly testable.
    nonisolated static func offlineSectionUpdate(loadState: SidebarDeviceLoadState, reason: String) -> OfflineSectionUpdate {
        guard case .offline(let currentReason) = loadState else { return .transition }
        return currentReason == reason ? .unchanged : .repaintReason
    }

    func applyRemoteDeviceSection(deviceID: String, result: Result<RemoteDeviceLoad, Error>, epoch: Int) {
        guard let index = host.deviceModel.deviceSections.firstIndex(where: { $0.deviceID == deviceID }) else { return }
        // A background refresh re-fetches each remote; only touch the outline when
        // the device's overview or load state actually changed, so unchanged polls
        // don't collapse expanded projects.
        let previousLoadState = host.deviceModel.deviceSections[index].loadState
        let wasLoaded = previousLoadState == .loaded
        switch result {
        case .success(let load):
            // Any overview that arrives — pulled, or pushed on the subscription — is evidence this
            // device answers, so it releases the hold a run of failed pulls put it under. Without this a
            // device that came back on its stream would still have its pulls suppressed until the last
            // hold elapsed.
            remoteOverviewPullBackoff.clear(deviceID: deviceID)
            // Compatibility/status can change while the overview stays identical (e.g. after a restart
            // updates a remote daemon), so the unchanged-check must include them or the badge/block
            // would keep showing the stale verdict until an unrelated overview change.
            let statusUnchanged =
                host.deviceModel.deviceSections[index].compatibility == load.compatibility
                && host.deviceModel.deviceSections[index].daemonStatus == load.daemonStatus
            host.deviceModel.deviceSections[index].daemonStatus = load.daemonStatus
            host.deviceModel.deviceSections[index].compatibility = load.compatibility
            host.daemonUpdate.maybeRequestSilentDaemonHandoff(deviceID: deviceID, status: load.daemonStatus)
            // Holds first, before this apply's prune can close the panes of an outstanding record, and
            // before the offer itself is raised: presentation waits until the overview below is installed,
            // because the offer reads its workspace names from it and would otherwise list the names (or
            // the bare directories) of the overview this response replaces.
            host.sessionRestore.updateHeldPanes()
            // If this device's block was showing, reconcile it against the fresh verdict/status — drop it
            // if now compatible, re-render it if the remedy changed (e.g. a staged update appeared while
            // still incompatible), otherwise leave it.
            host.daemonUpdate.reconcileCompatibilityBlock(deviceID: deviceID)
            guard let overview = load.overview else {
                // Reachable but wire-incompatible: present an empty loaded section so the sidebar shows
                // the compatibility badge instead of a generic offline error.
                // Capture (before clearing) whether a workspace of this device is the current selection —
                // its detail controls are about to become stale and must switch to the block.
                let selectedWorkspaceUnderThisDevice =
                    host.selectedWorkspaceID.map { wsID in
                        host.deviceModel.deviceSections[index].workspacesByProject.values.contains { $0.contains { $0.id == wsID } }
                    } ?? false
                let changed = Self.blockedSectionRebuildsOutline(
                    wasLoaded: wasLoaded, statusUnchanged: statusUnchanged, hadOverview: host.deviceModel.deviceSections[index].overview != nil)
                host.deviceModel.deviceSections[index].projects = []
                host.deviceModel.deviceSections[index].workspacesByProject = [:]
                host.deviceModel.deviceSections[index].workspaceRuntimeStatusByID = [:]
                host.deviceModel.deviceSections[index].alertsGroups = []
                host.deviceModel.deviceSections[index].overview = nil
                host.deviceModel.deviceSections[index].loadState = .loaded
                if changed { applySidebarDataChange() }
                if selectedWorkspaceUnderThisDevice, let verdict = load.compatibility {
                    host.showCompatibilityBlock(deviceID: deviceID, verdict: verdict)
                }
                updateAlertsSidebarBadge()
                host.browserSessions.stopRemoteBrowserForwards(deviceID: deviceID)
                host.ports.stopForwards(deviceID: deviceID)
                return
            }
            // Adopted ahead of the unchanged-check below, because the record and the overview change
            // independently: a delivery that teaches this client a new address for the device carries an
            // overview identical to the one already shown, and this is the record every later action and
            // resolver lookup for this device is taken from. Dropping it there would hand the endpoint
            // resolver a narrower candidate list than the one just learned.
            host.deviceModel.deviceSections[index].device = overview.device
            host.removeCodePaneRecoveryStateForDeletedWorkspaces(
                deviceID: deviceID, liveWorkspaceIDs: Set(overview.overview.workspaces.map(\.id)),
                previousWorkspaceIDs: Set(host.deviceModel.deviceSections[index].overview?.workspaces.map(\.id) ?? []))
            if wasLoaded, statusUnchanged, host.deviceModel.deviceSections[index].overview == overview.overview {
                // Ahead of the return, because "unchanged" is exactly the shape a restore answer produces:
                // the overview that first carried the restored sessions may have landed before the answer
                // registered what it was waiting for, and the refresh it then asks for comes back
                // identical. The claim is what hands each restored agent its predecessor's pane.
                host.sessionRestore.claimPanesForReportedSessions(deviceID: deviceID, overview: overview.overview)
                // The installed overview is this response's overview, so the offer reads current names.
                host.sessionRestore.maybePresentOfferSheet()
                updateAlertsSidebarBadge()
                return
            }
            let collapseStates = (try? SpacesClientDatabase.defaultDatabase().projectCollapseStates(deviceID: deviceID)) ?? [:]
            // Captured before the section is overwritten: a remote daemon posts no pane close at all, so
            // the difference between these two overviews is the only thing that names a session's
            // replacement on this client.
            let previousOverview = host.deviceModel.deviceSections[index].overview
            // Same capture-before-overwrite as `previousOverview` above, for the code-pane close diff
            // below: `workspaceRuntimeStatusByID` defaults to empty for a device section's first load (or
            // one recovered from the reachable-but-incompatible placeholder, which clears it), so diffing
            // against it seeds with no false transitions without needing a separate first-load guard.
            let previousWorkspaceRuntimeStatusByID = host.deviceModel.deviceSections[index].workspaceRuntimeStatusByID
            let content = DeviceSectionContent.derive(
                from: overview.overview, deviceID: deviceID, deviceName: host.deviceModel.deviceSections[index].deviceName,
                projectCollapseStates: collapseStates)
            host.deviceModel.deviceSections[index].projects = content.projects
            host.deviceModel.deviceSections[index].workspacesByProject = content.workspacesByProject
            host.deviceModel.deviceSections[index].workspaceRuntimeStatusByID = content.workspaceRuntimeStatusByID
            host.deviceModel.deviceSections[index].alertsGroups = content.alertsGroups
            host.deviceModel.deviceSections[index].overview = overview.overview
            // A pushed remote overview can change what the palette may list (another client hiding a
            // workspace changes row visibility) without any local database write, so no snapshot reload
            // arrives to invalidate the palette's cached items. The unchanged-overview branch above
            // returns early, so this only fires when the remote section actually changed.
            host.commandPalette.invalidateCommandPaletteCache()
            host.deviceModel.deviceSections[index].loadState = .loaded
            // A paired device that rebooted or whose daemon crashed reports its record the moment it is
            // reachable again, and the offer for it is the same sheet This Mac's record gets. Raised here
            // rather than beside the status above so it lists this response's own workspace names, and
            // still ahead of the prune below, which the holds this recomputes protect the offered panes
            // from.
            host.sessionRestore.maybePresentOfferSheet()
            host.browserSessions.reconcileRemoteBrowserForwards(device: overview.device, overview: overview.overview)
            // Authoritative overview for this remote device: close any open pane whose session it no
            // longer retains so the pane cannot outlive the remote daemon's transcript garbage-collection.
            // The keep-set is the remote daemon's own published retention rule
            // (`overview.retainedTerminalSessionIDs`), so an ended session held by any product row —
            // including a `runtime_targets` row after its shell exits — stays open for scrollback.
            // Only this success-with-overview branch prunes — the reachable-but-incompatible branch above
            // and the offline `.failure` branch below carry no overview, and absence of an overview is never
            // evidence a session's product row was removed.
            //
            // Hand over the panes whose runtime target merely swapped sessions before pruning could close
            // them. Runs unconditionally, even against an overview whose read predates a later pane claim:
            // `epoch` (stamped when the pull started or the push was received) is compared below BEFORE
            // this call (the retarget itself bumps the epoch when it claims a pane, so comparing after
            // would wrongly treat a fresh, non-stale overview as stale). A stale overview diffed against
            // the newer installed rows can only produce reversed pairings, which
            // `TerminalSessionReplacementDiff`'s createdAt gate drops, and `retargetPaneForReplacement`
            // no-ops when the replacement already has a pane, so retargeting from stale data is safe.
            // Skipping it here instead would permanently lose a pairing this overview was the only carrier
            // of: the next apply's previous overview already contains the replacement, so the pairing
            // could never be recovered and the predecessor's pane would be pruned outright.
            let epochWasFreshBeforeRetarget = epoch == host.panelCoordinator.paneReplacementEpoch
            host.retargetReplacedTerminalPanes(previousOverview: previousOverview, overview: overview.overview, deviceID: deviceID)
            // Pruning, unlike the retarget above, is skipped when this overview predates a pane
            // replacement: its keep-set was built before the replacement, so it cannot name the
            // replacement session, and pruning against it would close the pane that was just claimed. The
            // activity that bumped the epoch also produces a fresher overview (the daemon's own state
            // changed), and that overview prunes normally once it arrives, so a skipped prune self-heals.
            if epochWasFreshBeforeRetarget {
                host.panelCoordinator.pruneOpenPanes(
                    deviceID: deviceID, catalogSessionIDs: OpenPanePruning.referencedTerminalSessionIDs(overview: overview.overview))
            }
            // Unlike the terminal prune above, this runs unconditionally (see the local-path sibling in
            // `applySidebarDataSnapshot` above for the full rationale): a code pane has no session for
            // a pane-replacement race to protect, so skipping it here for a stale epoch would let a
            // remote workspace deletion that arrives mid-race go unpruned indefinitely — the next
            // identical overview early-returns above before it could retry.
            if let orphan = host.panelCoordinator.pruneOpenCodePanes(
                deviceID: deviceID, liveWorkspaceIDs: OpenPanePruning.editorEligibleWorkspaceIDs(overview: overview.overview))
            {
                host.resolveOrphanedGlobalEditorPane(excluding: orphan.workspaceID)
            }
            // Same just-installed overview carries this device's agent rows too, so a code pane's
            // assigned-agent dropdown stays current with whatever just spawned/exited.
            host.panelCoordinator.updateCodePaneAgents(deviceID: deviceID, hosting: host)
            // Terminal panes close on an externally initiated stop via session pruning above (their
            // sessions leave the overview's keep-set); a code pane has no session, so this same run-state
            // transition is its only close signal. Deliberately outside the `epochWasFreshBeforeRetarget`
            // gate above, mirroring the local-path close beside `tearDownBrowserSessionsForStoppedOrDeletedWorkspaces`:
            // a run-state transition is unrelated to pane replacement. Only reached here, in the
            // successfully-loaded-with-overview branch — never for the reachable-but-incompatible or
            // offline `.failure` paths, whose overviews are not this device's authoritative state. The
            // transition-observation limit accepted at the local-path close (a stop completed while this
            // app was not running) applies identically here.
            host.panelCoordinator.closeCodePanes(
                deviceID: deviceID,
                workspaceIDs: Set(
                    Self.workspaceIDsTransitionedToNotRunning(
                        previous: previousWorkspaceRuntimeStatusByID, current: content.workspaceRuntimeStatusByID)))
            // The remote daemon cannot close this Mac's Chrome tabs, so a stop or delete made by another
            // client reaches them only through this diff (#800).
            tearDownBrowserSessionsForStoppedOrDeletedWorkspaces(
                previous: previousWorkspaceRuntimeStatusByID, current: content.workspaceRuntimeStatusByID, previousOverview: previousOverview)
        case .failure(let error):
            let reason = error.localizedDescription
            let update = Self.offlineSectionUpdate(loadState: host.deviceModel.deviceSections[index].loadState, reason: reason)
            // Trace the transition and any later change of reason. An unchanged repeat — every watchdog
            // probe of a device that stays down — says nothing new and would grow without bound.
            if update != .unchanged { DeviceLinkTrace.log(deviceID: deviceID, event: "section_offline", detail: "reason=\(reason)") }
            switch update {
            case .unchanged: return
            case .repaintReason:
                // Already offline, with a newer reason: freezing the reason at the first failure leaves
                // the user reading a stale explanation (e.g. the original stream-closed message) for the
                // whole outage. The caption's tooltip is copied out of the load state when the row's cell
                // is built, so the new reason only reaches the user by rebuilding that row — and only
                // that row, because the outline's contents are unchanged.
                host.deviceModel.deviceSections[index].loadState = .offline(reason)
                host.outlineView.reloadItem(outlineItemRef(for: .device(deviceID)))
                return
            case .transition: break
            }
            // The device keeps its rows, its alerts, and its overview for the whole outage: they stay in
            // the merged sidebar data (dimmed, and the section caption reads "offline"), so the user can
            // keep browsing what the device last reported and the selection under it stays valid. The
            // overview is what makes that browsable — every detail surface reads the workspace out of it
            // (`deviceWorkspaceSummary`), and a row whose overview is missing shows a loading placeholder
            // and asks for a sidebar reload, which against a dead device is a reload loop. It is also
            // what keeps an open pane's session resolving to its workspace while the device is away.
            // Drop the prior verdict so an offline device shows "offline" rather than a stale Resolve
            // button / restart block from when it was last reachable-but-incompatible. Only a failed
            // pull reaches this for an incompatible device — its stream's disconnects are filtered out
            // by `streamDisconnectReportsAnOutage` — so the verdict is dropped on evidence the device
            // stopped answering at all, never on the stream dying the way an old daemon's always does.
            host.deviceModel.deviceSections[index].compatibility = nil
            host.deviceModel.deviceSections[index].daemonStatus = nil
            host.deviceModel.deviceSections[index].loadState = .offline(reason)
            host.daemonUpdate.reconcileCompatibilityBlock(deviceID: deviceID)
            host.browserSessions.stopRemoteBrowserForwards(deviceID: deviceID)
            host.ports.stopForwards(deviceID: deviceID)
        }
        applySidebarDataChange()
        updateAlertsSidebarBadge()
        host.reopenPersistedPanelWindowsIfPossible()
        // The Alerts pane's cards and `alertsFocusRequestMap` were built from the pre-rebuild groups, so
        // when it is visible it must be rebuilt to pick up this device's new state — its alerts stay
        // listed, marked stale. The Automations pane is rebuilt for the same reason: its tables and run
        // cards were rendered from the pre-rebuild sections. The selection itself is deliberately left
        // alone: an unreachable device's rows stay in the merged data, so a selection under it is still
        // valid and its detail pane still renders from the retained overview. Only the pane's controls
        // have to be rebuilt, and only when this device crossed into or out of being actionable — every
        // earlier branch of the switch returned for a report that changed nothing.
        if host.showingAlerts {
            host.alerts.showAlertsDetail()
        } else if host.showingAutomations {
            host.showAutomationsDetail()
        } else if host.showingResources {
            host.showResourcesDetail()
        } else if host.showingUsage {
            host.showUsageDetail()
        } else if host.showingPorts {
            host.showPortsDetail()
        } else if host.showingPrompts {
            host.showPromptsDetail()
        } else if host.showingSessions {
            host.showSessionsDetail()
        } else if AppKitController.shouldRebuildWorkspaceDetailForDeviceLoadStateChange(
            visibleDetailWorkspaceDeviceID: host.visibleWorkspaceDetailDeviceID(), deviceID: deviceID, previousLoadState: previousLoadState,
            newLoadState: host.deviceModel.deviceSections[index].loadState)
        {
            host.refreshSelection()
        } else if host.visibleWorkspaceDetailDeviceID() == deviceID, let visibleWorkspaceID = host.detailPane.workspaceID,
            findWorkspace(id: visibleWorkspaceID) == nil
        {
            // A loaded overview is authoritative about removals, and a loaded-to-loaded update crosses no
            // load-state transition for the branch above to notice. When this device's fresh overview no
            // longer lists the workspace on screen — deleted from another client — reconcile now, so the
            // stale pane resolves to the placeholder instead of waiting out the next local reload. Fires
            // only on an actual removal: the offline branch retains the device's rows, and the
            // wire-incompatible branch returns above after presenting its block.
            host.refreshSelection()
        }
    }

    /// Recomputes the flat, id-keyed sidebar dictionaries as the union of every device section,
    /// including the ones that are not loaded: an unreachable device keeps its rows listed for the whole
    /// outage, and id-based lookups resolve through this merged data, so excluding it would both erase
    /// its subtree and make every workspace under it unresolvable.
    ///
    /// Every path that installs a device overview funnels through here — the local snapshot, the remote
    /// pull/subscription, and a mutation response — so this is also where surfaces that read those
    /// overviews but are re-derived by nothing else get refreshed. Global panel windows are the one such
    /// surface: a rename reaches this client only in an overview, and no overview update re-renders a
    /// global panel window (see `PanelCoordinator.refreshGlobalPanelTitles`).
    func rebuildFlatSidebarData() {
        // `host.deviceModel.projects` is about to be reassigned wholesale (the only place that happens),
        // and `host.deviceModel.deviceSections`'s structural changes — the only kind that move an entry's position —
        // are always already committed by the time this runs (every insert/append site reaches this
        // function synchronously before anything reads a row again); see `projectsByID`/
        // `deviceSectionsByID`'s doc comments. Clearing both here is exact for both.
        projectsByID = nil
        deviceSectionsByID = nil
        let merged = AppKitController.mergedSidebarData(sections: host.deviceModel.deviceSections)
        host.deviceModel.projects = merged.projects
        host.deviceModel.workspacesByProject = merged.workspacesByProject
        host.deviceModel.workspaceRuntimeStatusByID = merged.workspaceRuntimeStatusByID
        host.deviceModel.alertsGroups = merged.alertsGroups
        // Every path that installs alerts groups lands here, so this is where a bell in the pane the user
        // is typing in gets consumed, before anything reads the groups for the badge, the list, or the
        // cycling row's Alerts count, which `applySidebarDataChange` repaints right after this merge.
        host.alerts.consumeFocusedSessionBellAlerts()
        // The same funnel tells the visit tracker a new alert may have arrived for the watched terminal.
        host.refreshTerminalVisit()
        host.panelCoordinator.refreshGlobalPanelTitles()
        // A brief reaches this client only in a coding-agent row of an overview, so this is where every
        // open pane's brief column, and the footer glyph that toggles it, follows the installed rows.
        host.panelCoordinator.refreshAgentBriefs()
        // A prompt library change reaches this client only as a revision in an overview, so this is where
        // the devices whose revision moved are fetched, and where a device leaving drops its prompts.
        host.prompts.reconcileDevices()
    }

    /// The single entry point for "the sidebar's data changed": re-merges the device sections and then
    /// repaints only what the change actually altered.
    ///
    /// A paired device with live terminal sessions pushes a changed overview several times a second, and
    /// nearly every one of those changes touches a single row. `NSOutlineView.reloadData()` rebuilds
    /// every row view from scratch — tens of milliseconds of main-thread layout on a populated sidebar —
    /// so the outline is reloaded wholesale only when the rows themselves changed (added, removed, or
    /// reordered); otherwise each row whose rendered content changed is reloaded on its own.
    func applySidebarDataChange() {
        // Device load-state and update-channel changes land here. The Devices settings pane paints a status
        // dot and a pre-release checkbox per device, so it repaints from them when it is open and no-ops
        // otherwise.
        host.devicePairing.refreshDeviceSettingsForDeviceStatusChange()
        host.usage.deviceStateChanged()
        rebuildFlatSidebarData()
        // An agent changing state, an alert arriving or being dismissed, or a workspace appearing
        // changes what the cycling row counts, so the count follows the applied data.
        // `refreshCycleModeRow` itself starts the Chrome half of that count off the main actor, capped
        // to once per couple of seconds: see `WindowFocusController.refreshCycleModeBrowserState`.
        refreshCycleModeRow()
        // Until `attachOutlineView` wires the outline's data source (the window build runs on a
        // deferred launch task, so an IPC-triggered reload can get here first; issue #581), there is
        // nothing to diff or paint: `reloadData()` on an unattached outline is a silent no-op, and
        // advancing `lastOutlineRowSnapshot` past it would make every later diff compare against rows
        // that were never painted, leaving the outline permanently missing rows. The model rebuild
        // above still runs so launch-time lookups resolve; the attach then repaints (via
        // `needsApplyAfterOutlineAttach`), diffing from the still-nil baseline and rebuilding wholesale.
        guard host.outlineView.dataSource != nil else {
            needsApplyAfterOutlineAttach = true
            return
        }
        let snapshot = outlineRowSnapshot()
        let verdict = SidebarOutlineDiff.compute(previous: lastOutlineRowSnapshot, current: snapshot.rows)
        lastOutlineRowSnapshot = snapshot.rows
        switch verdict {
        case .unchanged: break
        case .rowsChanged(let cacheKeys):
            // No height notification is owed: `heightOfRowByItem` reads only the selection and whether a
            // runtime target is last in its workspace's list, and neither can change while the row keys
            // stay identical — a selection move has its own reload path, which does note the heights.
            for cacheKey in cacheKeys {
                guard let item = snapshot.itemsByCacheKey[cacheKey] else { continue }
                // Refreshing the cached ref's item is what makes this atomic: the row's model and its view
                // are updated together, under the identity NSOutlineView already tracks.
                host.outlineView.reloadItem(outlineItemRef(for: item))
            }
        case .structureChanged: reloadOutlinePreservingSelection()
        }
    }

    /// Repaints the whole outline and puts the outline's own selection back on the selected workspace.
    ///
    /// `NSOutlineView.reloadData()` drops the selected row and, unlike a collapse or a `deselectAll`,
    /// posts no selection-change notification for it — so without this the outline is left with nothing
    /// selected while `selectedWorkspaceID` still names a row that is right there on screen, and the next
    /// click on that row is the only thing that would ever put them back in agreement. Structural changes
    /// arrive constantly under a live workspace (every session start or exit adds or removes a
    /// runtime-target row, and a device section changing load state re-parents every project row under
    /// device headers), so this is the common case, not an edge one.
    ///
    /// Re-asserting is suppressed because it is a repaint, not navigation: the delegate would otherwise
    /// re-present the detail pane as `.userNavigation`, which closes an open form window — a background
    /// reload must never do that. A selection whose row the reload did not bring back (its project is
    /// collapsed, or the workspace is gone) leaves the outline unselected, which is what the state is.
    private func reloadOutlinePreservingSelection() {
        let selectedWorkspaceID = host.selectedWorkspaceID
        host.outlineView.reloadData()
        applySidebarProjectExpansionState()
        guard let selectedWorkspaceID, let (_, workspace) = findWorkspace(id: selectedWorkspaceID) else { return }
        host.suppressOutlineSelectionChanges = true
        selectWorkspace(workspace)
        host.suppressOutlineSelectionChanges = false
    }

    /// Rebuilds the whole outline and re-applies expansion, for the paths that repaint wholesale for
    /// reasons the row diff does not model — a mutation response that also moves the selection, the local
    /// compatibility block, the pending-deletion marking.
    ///
    /// Refreshing the stored snapshot is the point of routing them here: without it the next diff would
    /// run against a baseline older than what is painted, and a change that happens to restore that
    /// baseline would be called unchanged, leaving the stale rows on screen.
    func fullReloadSidebarOutline() {
        reloadOutlinePreservingSelection()
        lastOutlineRowSnapshot = outlineRowSnapshot().rows
    }

    /// Walks the outline's logical tree — the same enumeration the `NSOutlineViewDataSource` methods
    /// serve — signing each node, and returns the rows in order plus the item behind each cache key so a
    /// changed row can be reloaded.
    ///
    /// The children of a collapsed project are deliberately left out. A project's collapse state arrives
    /// in the applied data (it is a `ProjectSummary` field, read back from the client database on every
    /// overview install), and the only code that materializes or hides those rows is
    /// `applySidebarProjectExpansionState`, which runs on the wholesale path — so omitting them makes a
    /// collapse flip a structural change, which is exactly what it is. Workspace expansion is the
    /// opposite: client-only view state that never rides in the applied data and is materialized by the
    /// click and selection handlers themselves, so a collapsed workspace's target rows stay listed here
    /// and a change to one costs a reload of a row that is not currently on screen.
    private func outlineRowSnapshot() -> (rows: [SidebarOutlineRow], itemsByCacheKey: [String: OutlineItem]) {
        var rows: [SidebarOutlineRow] = []
        var itemsByCacheKey: [String: OutlineItem] = [:]
        func append(_ item: OutlineItem, _ signature: SidebarRowSignature) {
            let cacheKey = item.cacheKey
            rows.append(SidebarOutlineRow(cacheKey: cacheKey, signature: signature))
            itemsByCacheKey[cacheKey] = item
        }

        let treatments = host.deviceModel.deviceSections.reduce(into: [String: SidebarRowDeviceTreatment]()) { treatments, section in
            treatments[section.deviceID] = SidebarRowDeviceTreatment(loadState: section.loadState, displayName: section.displayName)
        }
        func treatment(deviceID: String) -> SidebarRowDeviceTreatment {
            treatments[deviceID] ?? SidebarRowDeviceTreatment(loadState: nil, displayName: nil)
        }

        func appendProjects(deviceID: String) {
            let device = treatment(deviceID: deviceID)
            for project in deviceProjects(deviceID: deviceID) {
                append(.project(project), projectRowSignature(project: project, device: device))
                guard !project.isCollapsed else { continue }
                guard project.isGitRepo else {
                    guard let workspace = nonGitProjectTargetWorkspace(project) else { continue }
                    for item in nonGitProjectRuntimeTargetChildren(project) {
                        append(
                            .runtimeTarget(project, workspace, item),
                            runtimeTargetRowSignature(workspace: workspace, item: item, nestedUnderWorkspace: false, device: device))
                    }
                    continue
                }
                let workspaces = visibleWorkspaces(projectID: project.id)
                guard !workspaces.isEmpty else {
                    append(.emptyProject(project), .emptyProject(SidebarEmptyProjectRowSignature(device: device)))
                    continue
                }
                for workspace in workspaces {
                    append(.workspace(project, workspace), workspaceRowSignature(workspace: workspace, device: device))
                    for item in workspaceRuntimeTargetChildren(workspace) {
                        append(
                            .runtimeTarget(project, workspace, item),
                            runtimeTargetRowSignature(workspace: workspace, item: item, nestedUnderWorkspace: true, device: device))
                    }
                }
            }
        }

        if showsDeviceHeaders {
            for section in host.deviceModel.deviceSections {
                append(.device(section.deviceID), deviceRowSignature(section: section))
                appendProjects(deviceID: section.deviceID)
            }
        } else {
            appendProjects(deviceID: singleDeviceID)
        }
        return (rows, itemsByCacheKey)
    }

    private func deviceRowSignature(section: DeviceSection) -> SidebarRowSignature {
        // The compatibility branch the cell takes ahead of the caption, collapsed to what it renders.
        let compatibilityActionTitle: String? = {
            guard let compatibility = section.compatibility, !compatibility.isCompatible else { return nil }
            return compatibility == .clientTooOld ? "Update app" : "Resolve"
        }()
        return .device(
            SidebarDeviceRowSignature(
                displayName: section.displayName, loadState: section.loadState, compatibilityActionTitle: compatibilityActionTitle,
                isLocal: section.isLocal, offersRetry: deviceSectionOffersRetry(deviceID: section.deviceID),
                isUpdatePending: section.daemonStatus?.isUpdatePending == true,
                offersSelfUpdate: deviceHeaderOffersSelfUpdate(deviceID: section.deviceID, section: section)))
    }

    /// Shared by the header cell and its row signature so the pill and the repaint trigger cannot disagree.
    private func deviceHeaderOffersSelfUpdate(deviceID: String, section: DeviceSection?) -> Bool {
        SidebarDeviceSectionStatus.offersSelfUpdate(
            compatibility: section?.compatibility, isUpdateStaged: section?.daemonStatus?.isUpdatePending == true,
            presentation: host.daemonUpdate.selfUpdatePresentation(deviceID: deviceID))
    }

    private func projectRowSignature(project: ProjectSummary, device: SidebarRowDeviceTreatment) -> SidebarRowSignature {
        let standInWorkspace = nonGitProjectTargetWorkspace(project)
        return .project(
            SidebarProjectRowSignature(
                device: device, project: project, standInWorkspace: standInWorkspace,
                standInRuntimeStatus: standInWorkspace.flatMap { host.deviceModel.workspaceRuntimeStatusByID[$0.id] },
                standInAttentionStatus: standInWorkspace.map { workspaceAttentionStatus(workspaceID: $0.id) },
                standInIsPendingDeletion: standInWorkspace.map { host.isWorkspaceMarkedDeleting($0.id) } ?? false,
                isExpandable: project.isGitRepo || !nonGitProjectRuntimeTargetChildren(project).isEmpty))
    }

    private func workspaceRowSignature(workspace: WorkspaceSummary, device: SidebarRowDeviceTreatment) -> SidebarRowSignature {
        .workspace(
            SidebarWorkspaceRowSignature(
                device: device, workspace: workspace, runtimeStatus: host.deviceModel.workspaceRuntimeStatusByID[workspace.id],
                attentionStatus: workspaceAttentionStatus(workspaceID: workspace.id), isPendingDeletion: host.isWorkspaceMarkedDeleting(workspace.id),
                isExpanded: isWorkspaceExpanded(workspace.id), hasRuntimeTargets: !runtimeTargetItems(workspaceID: workspace.id).isEmpty))
    }

    private func runtimeTargetRowSignature(
        workspace: WorkspaceSummary, item: SidebarRuntimeTargetItem, nestedUnderWorkspace: Bool, device: SidebarRowDeviceTreatment
    ) -> SidebarRowSignature {
        .runtimeTarget(
            SidebarRuntimeTargetRowSignature(
                device: device, item: item, nestedUnderWorkspace: nestedUnderWorkspace,
                isRenaming: renamingRuntimeTarget.map { $0.workspaceID == workspace.id && $0.item.key == item.key } ?? false,
                isFocusMarked: isFocusMarked(item)))
    }

    /// Resolves a project by id through `projectsByID`, rebuilding that position index on first use
    /// after an invalidation. The single lookup every other project-by-id site in this file now goes
    /// through, so the outline's per-row and data-source paths pay for one linear scan per reload
    /// instead of one per row queried.
    private func project(id projectID: String) -> ProjectSummary? {
        if projectsByID == nil {
            projectsByID = host.deviceModel.projects.enumerated().reduce(into: [:]) { index, entry in index[entry.element.id] = entry.offset }
        }
        guard let index = projectsByID?[projectID] else { return nil }
        return host.deviceModel.projects[index]
    }

    func deviceRecord(forDeviceID deviceID: String) -> SpacesPairedDeviceRecord? { deviceSection(id: deviceID)?.device }

    /// Resolves a device section by id through `deviceSectionsByID`, rebuilding that position index on
    /// first use after an invalidation. The single lookup every other device-section-by-id site in this
    /// file now goes through.
    func deviceSection(id deviceID: String) -> DeviceSection? {
        if deviceSectionsByID == nil {
            deviceSectionsByID = host.deviceModel.deviceSections.enumerated().reduce(into: [:]) { index, entry in
                index[entry.element.deviceID] = entry.offset
            }
        }
        guard let index = deviceSectionsByID?[deviceID] else { return nil }
        return host.deviceModel.deviceSections[index]
    }

    func findWorkspace(id: String) -> (ProjectSummary, WorkspaceSummary)? {
        // host.deviceModel.workspaceIndex is a flat id -> (projectID, workspace) map rebuilt alongside
        // workspacesByProject (see its didSet), so this is O(1) plus one linear scan over
        // projects (typically far smaller than projects x workspaces) instead of a nested scan.
        // `project(id:)` turns that linear scan into an O(1) lookup too, via `projectsByID`.
        guard let entry = host.deviceModel.workspaceIndex[id], let project = project(id: entry.projectID) else { return nil }
        return (project, entry.workspace)
    }

    func visibleWorkspaces(projectID: String) -> [WorkspaceSummary] {
        if let cached = visibleWorkspacesCache[projectID] { return cached }
        let project = project(id: projectID)
        let result = (host.deviceModel.workspacesByProject[projectID] ?? []).filter { SidebarVisibility.isVisibleWorkspace($0, inProject: project) }
            .sorted { lhs, rhs in
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
        visibleWorkspacesCache[projectID] = result
        return result
    }

    /// True when the sidebar groups projects under per-device header rows: whenever more than one device
    /// is paired, or when any section is not loaded so its caption — the only surface for an unreachable
    /// daemon's reason and its recovery button — still has a header row to render in (a single offline local
    /// device otherwise has no project rows and would show nothing, and a lone device retrying would
    /// lose the header the button it was clicked in lives on). A single loaded device stays a flat list.
    var showsDeviceHeaders: Bool {
        AppKitController.sidebarShowsDeviceHeaders(
            deviceCount: host.deviceModel.deviceSections.count,
            hasUnloadedSection: host.deviceModel.deviceSections.contains { $0.loadState != .loaded })
    }

    func deviceProjects(deviceID: String) -> [ProjectSummary] {
        SidebarVisibility.deviceProjects(host.deviceModel.projects, deviceID: deviceID, workspacesByProject: host.deviceModel.workspacesByProject)
    }

    func navigateSidebarSelection(direction: Int) -> Bool {
        // Built from the same per-device `deviceProjects(deviceID:)` partition the outline uses (it
        // hoists each device's home row to the front), one device section at a time in the outline's own
        // section order, rather than from `host.deviceModel.projects` directly: that raw list keeps the
        // daemon's name order, where `~` sorts last, so arrow navigation would land on a different row
        // than the outline shows for the same keystroke.
        let visibleWorkspaceIDsByProject = host.deviceModel.deviceSections.flatMap { section in
            deviceProjects(deviceID: section.deviceID).map { project in
                let visibleWorkspaceIDs = project.isCollapsed ? [] : visibleWorkspaces(projectID: project.id).map(\.id)
                return (project.id, visibleWorkspaceIDs)
            }
        }
        guard
            let target = AppKitController.sidebarArrowSelectionTarget(
                visibleWorkspaceIDsByProject: visibleWorkspaceIDsByProject, hiddenWorkspaceIDs: [], selectedProjectID: host.selectedProjectID,
                selectedWorkspaceID: host.selectedWorkspaceID, showingAlerts: host.showingAlerts, showingAutomations: host.showingAutomations,
                showingResources: host.showingResources, showingPorts: host.showingPorts, showingUsage: host.showingUsage,
                showingPrompts: host.showingPrompts,
                showingSessions: host.showingSessions, direction: direction)
        else { return false }
        if case .workspace(let workspaceID) = target, findWorkspace(id: workspaceID) == nil { return false }
        // Leaving the Prompts pane with unsaved edits asks first, so the move may run after the answer.
        host.prompts.confirmLeaving { [self] in
            switch target {
            case .alerts: host.alerts.showAlertsDetail(presentation: .userNavigation)
            case .automations: host.showAutomationsDetail()
            case .resources: host.showResourcesDetail()
            case .usage: host.showUsageDetail()
            case .ports: host.showPortsDetail()
            case .prompts: host.showPromptsDetail()
            case .sessions: host.showSessionsDetail()
            case .workspace(let workspaceID):
                guard let (_, workspace) = findWorkspace(id: workspaceID) else { return }
                selectWorkspace(workspace)
            }
        }
        return true
    }

    func selectWorkspace(_ workspace: WorkspaceSummary) {
        let owningProject = findWorkspace(id: workspace.id)?.0
        if let row = materializedSelectionRow(for: workspace, owningProject: owningProject) {
            host.outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            return
        }
        // Every landing in a mode that spans workspaces has to select the workspace it landed in, and a
        // collapsed git project materializes no row for its workspaces, so the row the selection needs is
        // not there to find. Expand the owning project first, through the same call the disclosure click
        // makes, so its persisted collapse state is updated the same way rather than diverging from what
        // is on screen. Alerts focus and the command palette run this same selection and are covered by it.
        //
        // Only navigation expands. `reloadOutlinePreservingSelection` re-asserts the selection under
        // `suppressOutlineSelectionChanges` because it is a repaint, and structural repaints arrive
        // several times a second under a live workspace: expanding there would reopen a project the user
        // collapsed, over and over, instead of leaving the outline unselected as that repaint intends.
        guard !host.suppressOutlineSelectionChanges, let owningProject, owningProject.isGitRepo, owningProject.isCollapsed else { return }
        toggleProjectExpanded(projectID: owningProject.id)
        guard let row = materializedSelectionRow(for: workspace, owningProject: owningProject) else { return }
        host.outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    /// The outline row that stands for `workspace`, or nil while none is materialized.
    ///
    /// A non-git project's single workspace has no dedicated row; its project row stands in for it, so
    /// that row is the answer instead of a `.workspace` item.
    private func materializedSelectionRow(for workspace: WorkspaceSummary, owningProject: ProjectSummary?) -> Int? {
        for row in 0..<host.outlineView.numberOfRows {
            guard let ref = host.outlineView.item(atRow: row) as? OutlineItemRef else { continue }
            switch ref.item {
            case .workspace(_, let ws) where ws.id == workspace.id: return row
            case .project(let project) where !project.isGitRepo && project.id == owningProject?.id: return row
            default: continue
            }
        }
        return nil
    }

    func orderedSidebarWorkspaces() -> [WorkspaceSummary] { host.deviceModel.projects.flatMap { visibleWorkspaces(projectID: $0.id) } }

    private var singleDeviceID: String { host.deviceModel.deviceSections.first?.deviceID ?? SpacesPairedDeviceRecord.localDeviceID }

    private func rootChildRef(index: Int) -> OutlineItemRef {
        if showsDeviceHeaders {
            let deviceID =
                (index >= 0 && index < host.deviceModel.deviceSections.count) ? host.deviceModel.deviceSections[index].deviceID : singleDeviceID
            return outlineItemRef(for: .device(deviceID))
        }
        let deviceProjects = deviceProjects(deviceID: singleDeviceID)
        let project = (index >= 0 && index < deviceProjects.count) ? deviceProjects[index] : (deviceProjects.first ?? Self.placeholderProject)
        return outlineItemRef(for: .project(project))
    }

    /// How a workspace's sidebar row renders and responds: normal, or marked while its delete runs.
    /// Every surface that treats a deleting row differently — the row cell, its children, selection, the
    /// context menu, the row click — reads this one state.
    private func workspaceRowState(_ workspaceID: String) -> AppKitController.SidebarWorkspaceRowState {
        AppKitController.sidebarWorkspaceRowState(isPendingDeletion: host.isWorkspaceMarkedDeleting(workspaceID))
    }

    /// The runtime-target rows shown under a workspace, memoized per workspace id.
    func runtimeTargetItems(workspaceID: String) -> [SidebarRuntimeTargetItem] {
        if let cached = runtimeTargetItemsCache[workspaceID] { return cached }
        let items = host.sidebarRuntimeTargetItems(workspaceID: workspaceID)
        runtimeTargetItemsCache[workspaceID] = items
        return items
    }

    private func workspaceAttentionStatus(workspaceID: String) -> SidebarAttentionStatus {
        SidebarAttentionStatus.highest(runtimeTargetItems(workspaceID: workspaceID).compactMap(\.attentionStatus))
    }

    /// A non-git project row stands in for its single workspace, so its outline
    /// children are that workspace's runtime targets.
    private func nonGitProjectTargetWorkspace(_ project: ProjectSummary) -> WorkspaceSummary? {
        guard !project.isGitRepo else { return nil }
        return visibleWorkspaces(projectID: project.id).first
    }

    /// How a project's sidebar row renders and responds. A non-git project row is its single workspace's
    /// row, so it reads that workspace's state and is marked while its delete runs — a project delete
    /// reported by another client marks the row here just as a workspace delete marks a `.workspace` row.
    private func projectRowState(_ project: ProjectSummary) -> AppKitController.SidebarWorkspaceRowState {
        AppKitController.sidebarProjectRowState(
            standInWorkspaceIsPendingDeletion: nonGitProjectTargetWorkspace(project).map { host.isWorkspaceMarkedDeleting($0.id) })
    }

    /// The runtime targets listed under a non-git project's stand-in row. A row marked as deleting lists
    /// none, matching `workspaceRuntimeTargetChildren`, so the subtree of a workspace on its way out is
    /// hidden whatever the user's expansion state.
    private func nonGitProjectRuntimeTargetChildren(_ project: ProjectSummary) -> [SidebarRuntimeTargetItem] {
        guard let workspace = nonGitProjectTargetWorkspace(project), projectRowState(project).listsRuntimeTargetChildren else { return [] }
        return runtimeTargetItems(workspaceID: workspace.id)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return showsDeviceHeaders ? host.deviceModel.deviceSections.count : deviceProjects(deviceID: singleDeviceID).count }
        if case .device(let deviceID) = (item as? OutlineItemRef)?.item { return deviceProjects(deviceID: deviceID).count }
        if case .project(let project) = (item as? OutlineItemRef)?.item {
            // Non-git projects own exactly one workspace (the project directory) and render
            // as a single flat row; their children are that workspace's runtime targets.
            guard project.isGitRepo else { return nonGitProjectRuntimeTargetChildren(project).count }
            return max(visibleWorkspaces(projectID: project.id).count, 1)
        }
        if case .workspace(_, let workspace) = (item as? OutlineItemRef)?.item { return workspaceRuntimeTargetChildren(workspace).count }
        return 0
    }

    /// The runtime targets listed as a workspace row's children. A row marked as deleting lists none, so
    /// its children are hidden whatever the user's expansion state.
    private func workspaceRuntimeTargetChildren(_ workspace: WorkspaceSummary) -> [SidebarRuntimeTargetItem] {
        guard workspaceRowState(workspace.id).listsRuntimeTargetChildren else { return [] }
        return runtimeTargetItems(workspaceID: workspace.id)
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        if case .device = (item as? OutlineItemRef)?.item { return true }
        if case .project(let project) = (item as? OutlineItemRef)?.item {
            guard project.isGitRepo else { return !nonGitProjectRuntimeTargetChildren(project).isEmpty }
            return true
        }
        if case .workspace(_, let workspace) = (item as? OutlineItemRef)?.item { return !workspaceRuntimeTargetChildren(workspace).isEmpty }
        return false
    }

    func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool { true }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        // A click or arrow key in the outline leaves the Prompts pane, so unsaved edits are settled first and
        // the selection is made afterwards. Programmatic selections do not pass through here and keep the draft.
        if host.showingPrompts, host.prompts.hasUnsavedEdits, isSelectableOutlineItem(item) {
            let row = outlineView.row(forItem: item)
            host.prompts.confirmLeaving { outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
            return false
        }
        return isSelectableOutlineItem(item)
    }

    private func isSelectableOutlineItem(_ item: Any) -> Bool {
        switch (item as? OutlineItemRef)?.item {
        case .device, .emptyProject, .runtimeTarget: return false
        // A row marked as deleting is inert: it refuses selection here, which also covers arrow-key
        // navigation and window cycling, since both select through the outline view. A non-git project's
        // row is its workspace's row, so it refuses selection on the same terms.
        case .workspace(_, let workspace): return workspaceRowState(workspace.id).isInteractive
        case .project(let project) where !project.isGitRepo: return projectRowState(project).isInteractive
        default: return true
        }
    }

    /// The out-of-range branches below (and in `rootChildRef`) exist only because a data source cannot
    /// refuse: AppKit asks for child `i` of a node it was just told has `n` children, and it computes both
    /// answers from the same main-thread data with nothing able to mutate it in between, so `i < n` always
    /// holds and none of them is reachable. They matter enough to keep honest because a ref is keyed by its
    /// item's `cacheKey`: the ones that fall back to an existing sibling would hand two rows the single ref
    /// AppKit tracks that row's identity by, which is exactly what breaks selection across a reload.
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return rootChildRef(index: index) }
        if case .device(let deviceID) = (item as? OutlineItemRef)?.item {
            let deviceProjects = deviceProjects(deviceID: deviceID)
            let project = (index >= 0 && index < deviceProjects.count) ? deviceProjects[index] : (deviceProjects.first ?? Self.placeholderProject)
            return outlineItemRef(for: .project(project))
        }
        if case .project(let project) = (item as? OutlineItemRef)?.item {
            if let workspace = nonGitProjectTargetWorkspace(project) {
                let items = nonGitProjectRuntimeTargetChildren(project)
                if index >= 0 && index < items.count { return outlineItemRef(for: .runtimeTarget(project, workspace, items[index])) }
            }
            let visible = visibleWorkspaces(projectID: project.id)
            guard !visible.isEmpty else { return outlineItemRef(for: .emptyProject(project)) }
            let workspace =
                (index >= 0 && index < visible.count ? visible[index] : nil)
                ?? WorkspaceSummary(id: "", branch: nil, baseBranch: nil, dir: "", isRunning: false, isHidden: false, isDefault: false)
            return outlineItemRef(for: .workspace(project, workspace))
        }
        if case .workspace(let project, let workspace) = (item as? OutlineItemRef)?.item {
            let items = workspaceRuntimeTargetChildren(workspace)
            if index >= 0 && index < items.count { return outlineItemRef(for: .runtimeTarget(project, workspace, items[index])) }
        }
        return outlineItemRef(for: .project(host.deviceModel.projects.first ?? Self.placeholderProject))
    }

    /// Rebuilds one device's header row alone, for a change the header shows that no section data moved
    /// with (an update attempt starting, or the wait for a restarting device running long).
    func reloadDeviceHeader(deviceID: String) { host.outlineView.reloadItem(outlineItemRef(for: .device(deviceID))) }

    private func outlineItemRef(for item: OutlineItem) -> OutlineItemRef {
        let key = item.cacheKey
        if let existing = outlineItemRefCache[key] {
            existing.item = item
            return existing
        }
        let ref = OutlineItemRef(item)
        outlineItemRefCache[key] = ref
        return ref
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let ref = item as? OutlineItemRef else { return nil }
        switch ref.item {
        // The device row is never dimmed: it carries the section's state, the failure reason, and the
        // action that recovers the device, which are the surfaces the outage is read and acted on through.
        case .device(let deviceID): return sidebarSectionRowCell(deviceID: deviceID)
        case .project(let project):
            // A non-git project row stands in for its single workspace, so it reads as
            // selected whenever that workspace is the active selection.
            let isSelected =
                project.isGitRepo
                ? host.selectedProjectID == project.id && host.selectedWorkspaceID == nil
                : host.selectedProjectID == project.id && host.selectedWorkspaceID != nil
            return dimmedForUnreachableDevice(projectRowCell(project: project, isSelected: isSelected), deviceID: project.deviceID)
        case .workspace(let project, let workspace):
            return dimmedForUnreachableDevice(
                workspaceRowCell(project: project, workspace: workspace, isSelected: host.selectedWorkspaceID == workspace.id),
                deviceID: project.deviceID)
        case .emptyProject(let project): return dimmedForUnreachableDevice(emptyProjectRowCell(project: project), deviceID: project.deviceID)
        case .runtimeTarget(let project, let workspace, let item):
            return dimmedForUnreachableDevice(
                runtimeTargetRowCell(workspace: workspace, item: item, nestedUnderWorkspace: project.isGitRepo), deviceID: project.deviceID)
        }
    }

    /// Applies the owning device's row treatment: a device that is not loaded keeps its rows listed —
    /// the whole point of an outage staying browsable — dimmed, with the device named in a tooltip so
    /// the state is readable from the row itself and not only from the section caption above it.
    private func dimmedForUnreachableDevice(_ cell: NSTableCellView, deviceID: String) -> NSTableCellView {
        guard let section = deviceSection(id: deviceID), section.loadState != .loaded else { return cell }
        cell.alphaValue = AppKitController.sidebarRowAlpha(loadState: section.loadState)
        // A retry leaves the rows dimmed while the section reads "loading…", so the tooltip is written
        // only for the state it would actually be true of.
        if section.loadState.isOffline { cell.toolTip = "\(section.displayName) is offline" }
        return cell
    }

    private func deviceSectionName(deviceID: String) -> String { deviceSection(id: deviceID)?.displayName ?? deviceID }

    /// Gathers this device's section facts and resolves what its header's caption area shows. The
    /// retry-availability read is the same one the button's action consults, so a visible recovery button
    /// always has something to attempt.
    private func deviceSectionStatus(deviceID: String) -> SidebarDeviceSectionStatus {
        guard let section = deviceSection(id: deviceID) else { return .none }
        return SidebarDeviceSectionStatus.resolve(
            loadState: section.loadState, isLocal: section.isLocal, offersRetry: deviceSectionOffersRetry(deviceID: deviceID),
            isUpdatePending: section.daemonStatus?.isUpdatePending == true)
    }

    /// Renders a paired device as a quiet, non-interactive section caption. The device node stays a
    /// structural parent of its project rows (always expanded), so the caption carries no chevron or
    /// selection chrome; load state is shown inline as muted trailing text, or — where the state is
    /// actionable — as the tinted button that both reports and recovers it.
    private func sidebarSectionRowCell(deviceID: String) -> NSTableCellView {
        let cell = NSTableCellView()

        let nameLabel = NSTextField(labelWithString: deviceSectionName(deviceID: deviceID).localizedUppercase)
        nameLabel.font = Typography.metadataTitle
        nameLabel.textColor = .secondaryLabelColor
        nameLabel.lineBreakMode = .byTruncatingTail

        let contentRow = NSStackView()
        contentRow.orientation = .horizontal
        contentRow.alignment = .centerY
        contentRow.spacing = 6
        contentRow.translatesAutoresizingMaskIntoConstraints = false
        contentRow.addArrangedSubview(nameLabel)
        contentRow.addArrangedSubview(NSView())

        let section = deviceSection(id: deviceID)
        if let compatibility = section?.compatibility, !compatibility.isCompatible {
            // Device headers are non-selectable, so an incompatible device's only affordance is this
            // caption button, which opens the compatibility block (restart/update) in the detail pane.
            let button = deviceHeaderCaptionButton(
                title: compatibility == .clientTooOld ? "Update app" : "Resolve", color: .systemOrange,
                action: #selector(compatibilityActionClicked(_:)), identifier: "compat:\(deviceID)")
            contentRow.addArrangedSubview(button)
        } else {
            // The offline reason (e.g. the daemon startup error) is surfaced on hover wherever the state
            // is drawn; the visible text stays terse so the sidebar does not widen.
            let offlineReason: String? = {
                guard case .offline(let message)? = section?.loadState, !message.isEmpty else { return nil }
                return message
            }()
            switch deviceSectionStatus(deviceID: deviceID) {
            case .caption(let text, let isFailure):
                let stateLabel = NSTextField(labelWithString: text)
                stateLabel.font = Typography.metadata
                stateLabel.textColor = isFailure ? sidebarFailedIndicatorColor() : .tertiaryLabelColor
                stateLabel.lineBreakMode = .byTruncatingTail
                stateLabel.setContentHuggingPriority(.required, for: .horizontal)
                stateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
                stateLabel.toolTip = offlineReason
                contentRow.addArrangedSubview(stateLabel)
            case .recoveryButton(let title):
                // Device headers are non-selectable, so this caption button is an offline device's only
                // per-device recovery; without it the user's only option is reloading the whole sidebar. It
                // also stands in for the offline caption, so it keeps the failed tint and the reason tooltip.
                let button = deviceHeaderCaptionButton(
                    title: title, color: sidebarFailedIndicatorColor(), action: #selector(deviceRetryClicked(_:)), identifier: "retry:\(deviceID)")
                button.toolTip = offlineReason
                contentRow.addArrangedSubview(button)
            case .none: break
            }
            if deviceHeaderOffersSelfUpdate(deviceID: deviceID, section: section) {
                // Accent, not orange: the device works, and an update is on offer or under way. It opens
                // the same block the incompatible device's button does.
                let button = deviceHeaderCaptionButton(
                    title: DaemonSelfUpdateCopy.updateButtonTitle, color: Theme.accent, action: #selector(selfUpdateActionClicked(_:)),
                    identifier: "selfupdate:\(deviceID)")
                contentRow.addArrangedSubview(button)
            }
        }

        cell.addSubview(contentRow)
        NSLayoutConstraint.activate([
            contentRow.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            contentRow.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            contentRow.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -4),
        ])
        return cell
    }

    private func projectRowCell(project: ProjectSummary, isSelected: Bool) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.setAccessibilityIdentifier("sidebar-project-\(project.id)")
        let usesGroupedWorkspaceSelection = isSelected && !project.isGitRepo && host.selectedWorkspaceID != nil
        // A non-git project row is its single workspace's row, so it carries that workspace's delete.
        let rowState = projectRowState(project)
        let standInAttentionStatus = nonGitProjectTargetWorkspace(project).map { workspaceAttentionStatus(workspaceID: $0.id) }
        cell.alphaValue = rowState.alpha

        let rowBackground = NSView()
        rowBackground.translatesAutoresizingMaskIntoConstraints = false
        rowBackground.wantsLayer = true
        rowBackground.layer?.cornerRadius = UIRadius.regular
        // Muted selection (design V2+V4) drops the full border everywhere; a selected standalone project row
        // reads from the neutral fill alone (the grouped case is drawn by the outline view's selection region).
        rowBackground.layer?.borderWidth = 0
        bindAppearanceReactiveLayer(rowBackground) { [weak self] view in
            view.layer?.backgroundColor =
                isSelected && !usesGroupedWorkspaceSelection ? self?.sidebarSelectedCardBackgroundColor().cgColor : NSColor.clear.cgColor
        }

        let titleLabel = NSTextField(labelWithString: project.name)
        titleLabel.font = Typography.sectionTitle
        titleLabel.textColor =
            standInAttentionStatus.map { sidebarAttentionTextColor($0, isSelected: isSelected) } ?? sidebarPrimaryTextColor(isSelected: isSelected)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setAccessibilityIdentifier("sidebar-project-title-\(project.id)")

        let leadingStack = NSStackView()
        leadingStack.orientation = .horizontal
        leadingStack.alignment = .centerY
        leadingStack.spacing = 6
        leadingStack.translatesAutoresizingMaskIntoConstraints = false
        leadingStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        leadingStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Every project row reserves a leading icon slot so titles align in one column, and the glyph
        // marks the row as a project (never a workspace, which lead with a status circle). A git project
        // shows a muted connected-nodes glyph; a non-git project is a plain directory, so it shows a
        // folder tinted by its single workspace's run state — green when running, muted when stopped —
        // which is a prominent status without mimicking a workspace's leading dot.
        // While the stand-in row's delete runs, that slot carries a spinner instead of the folder, the way
        // a workspace row trades its status dot for one: the run state it would report is on its way out.
        let leadingIndicator: NSView
        if rowState.showsDeletingProgress, let workspace = nonGitProjectTargetWorkspace(project) {
            leadingIndicator = deletingProgressIndicator(workspaceID: workspace.id)
        } else {
            let leadingIcon = NSImageView()
            if project.isGitRepo {
                // The marketing site's project glyph (connected nodes) marks a git project without reading
                // as the ubiquitous branch icon.
                leadingIcon.image = RowPrimitives.projectGlyphImage
                leadingIcon.contentTintColor = .tertiaryLabelColor
                leadingIcon.toolTip = "Git repository"
            } else {
                let attentionStatus = standInAttentionStatus ?? .inactive
                // The house marks the row as the device's own home directory rather than a project the
                // user added; it wears the same run-state tint as the folder glyph below because it
                // stands in for its single workspace exactly the way a non-git project row does.
                let symbolName = project.kind == .home ? "house.fill" : "folder.fill"
                leadingIcon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: sidebarAttentionDescription(attentionStatus))
                leadingIcon.contentTintColor = sidebarAttentionColor(attentionStatus)
                leadingIcon.toolTip = sidebarAttentionDescription(attentionStatus)
            }
            leadingIndicator = leadingIcon
        }
        leadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        leadingIndicator.widthAnchor.constraint(equalToConstant: 13).isActive = true
        leadingIndicator.heightAnchor.constraint(equalToConstant: 13).isActive = true
        leadingStack.addArrangedSubview(leadingIndicator)
        leadingStack.addArrangedSubview(titleLabel)

        // Every other project row's title already names its folder (its own name, or the branch); `~`
        // does not say which directory it is, so the home row alone trails its title with the path.
        if project.kind == .home {
            let detailLabel = NSTextField(labelWithString: project.dir)
            detailLabel.font = Typography.rowDetail
            detailLabel.textColor = .secondaryLabelColor
            detailLabel.lineBreakMode = .byTruncatingTail
            detailLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            detailLabel.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
            detailLabel.setAccessibilityIdentifier("sidebar-project-detail-\(project.id)")
            leadingStack.addArrangedSubview(detailLabel)
        }

        let accessoryStack = NSStackView()
        accessoryStack.orientation = .horizontal
        accessoryStack.alignment = .centerY
        // Match the workspace row's trailing spacing (and inset, below) so the gear and chevron
        // line up in the same columns across project and workspace rows.
        accessoryStack.spacing = 6
        accessoryStack.translatesAutoresizingMaskIntoConstraints = false
        accessoryStack.setContentHuggingPriority(.required, for: .horizontal)
        // Both git and non-git project rows open project settings. A non-git project stands in for
        // its single workspace, and its project template is kept in sync with that workspace (see
        // updateProjectConfig), so editing project settings edits the config that actually runs while
        // still exposing project-level Delete and spaces.yaml import/export.
        let settingsButton = host.sidebarRowIconButton(
            symbol: "gearshape", tooltip: "Project settings for \(project.name)", action: #selector(AppKitController.showProjectSettings(_:)))
        settingsButton.identifier = NSUserInterfaceItemIdentifier(project.id)
        settingsButton.setAccessibilityIdentifier("sidebar-project-settings-\(project.id)")
        let projectActions = AppKitController.sidebarProjectActions(isGitRepo: project.isGitRepo, kind: project.kind)
        // A marked row carries no controls, like the workspace row it stands in for: opening settings for
        // a project whose sole workspace is being removed is an interaction the row refuses. (Add
        // Workspace belongs to git projects only, whose rows stand in for nothing and are never marked.)
        if projectActions.showsSettings, rowState.isInteractive { accessoryStack.addArrangedSubview(settingsButton) }

        let contentRow = NSStackView()
        contentRow.orientation = .horizontal
        contentRow.alignment = .centerY
        contentRow.spacing = 8
        contentRow.translatesAutoresizingMaskIntoConstraints = false
        contentRow.addArrangedSubview(leadingStack)
        contentRow.addArrangedSubview(NSView())
        contentRow.addArrangedSubview(accessoryStack)

        rowBackground.addSubview(contentRow)
        cell.addSubview(rowBackground)
        NSLayoutConstraint.activate([
            rowBackground.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            rowBackground.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
            rowBackground.topAnchor.constraint(equalTo: cell.topAnchor, constant: 2),
            rowBackground.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -2),

            contentRow.leadingAnchor.constraint(equalTo: rowBackground.leadingAnchor, constant: 10),
            // -12 matches the workspace card's content trailing inset so the gear/chevron columns align.
            contentRow.trailingAnchor.constraint(equalTo: rowBackground.trailingAnchor, constant: -12),
            contentRow.topAnchor.constraint(equalTo: rowBackground.topAnchor, constant: 3),
            contentRow.bottomAnchor.constraint(equalTo: rowBackground.bottomAnchor, constant: -3),
        ])
        if projectActions.showsAddWorkspace {
            let addButton = host.sidebarRowIconButton(
                symbol: "plus", tooltip: "New workspace in \(project.name)", action: #selector(AppKitController.addWorkspace(_:)))
            addButton.identifier = NSUserInterfaceItemIdentifier(project.id)
            addButton.setAccessibilityIdentifier("sidebar-project-add-workspace-\(project.id)")
            // Creating a workspace runs on the owning daemon, so it is offered only while that device
            // can service it. The settings gear beside it stays enabled: the dialog reads the cached
            // config, and only its saves are refused.
            host.disableWhenDeviceCannotAct(addButton, deviceID: project.deviceID)
            accessoryStack.addArrangedSubview(addButton)
        }
        // A project row carries a right-edge disclosure chevron mirroring its collapse state. A git
        // project is always collapsible (it can hold workspaces); a non-git project is collapsible
        // only when its single workspace has runtime targets to hide.
        if outlineView(host.outlineView, isItemExpandable: OutlineItemRef(.project(project))) {
            let isExpanded = !project.isCollapsed
            let chevron = host.sidebarRowChevronButton(
                expanded: isExpanded, tooltip: isExpanded ? "Collapse \(project.name)" : "Expand \(project.name)",
                action: #selector(AppKitController.toggleSidebarProjectDisclosure(_:)))
            chevron.identifier = NSUserInterfaceItemIdentifier(project.id)
            chevron.setAccessibilityIdentifier("sidebar-project-disclosure-\(project.id)")
            accessoryStack.addArrangedSubview(chevron)
        }
        return cell
    }

    private func emptyProjectRowCell(project: ProjectSummary) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.setAccessibilityIdentifier("sidebar-project-empty-\(project.id)")

        let hintLabel = NSTextField(labelWithString: "No workspaces yet")
        hintLabel.font = NSFontManager.shared.convert(Typography.rowDetail, toHaveTrait: .italicFontMask)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(hintLabel)
        NSLayoutConstraint.activate([
            // Align with the indented workspace rows this placeholder stands in for.
            hintLabel.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Self.workspaceIndent + 12),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -10),
            hintLabel.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private func workspaceRowCell(project: ProjectSummary, workspace: WorkspaceSummary, isSelected: Bool) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.setAccessibilityIdentifier("sidebar-workspace-\(workspace.id)")
        let rowState = workspaceRowState(workspace.id)
        cell.alphaValue = rowState.alpha

        let cardView = NSView()
        cardView.translatesAutoresizingMaskIntoConstraints = false
        cardView.setAccessibilityIdentifier("sidebar-workspace-card-\(workspace.id)")
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = UIRadius.regular
        cardView.layer?.borderWidth = 0
        bindAppearanceReactiveLayer(cardView) { [weak self] view in
            view.layer?.borderColor = self?.sidebarCardBorderColor(isSelected: true).cgColor
            view.layer?.backgroundColor = NSColor.clear.cgColor
        }

        let contentStack = NSStackView()
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 4
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6
        titleRow.translatesAutoresizingMaskIntoConstraints = false

        let attentionStatus = workspaceAttentionStatus(workspaceID: workspace.id)
        // While the delete runs, the row's leading indicator is a spinner: the workspace's run state is on
        // its way out and says nothing the user can act on, so the row reports the delete instead.
        let statusIndicator = rowState.showsDeletingProgress ? deletingProgressIndicator(workspaceID: workspace.id) : statusDot(attentionStatus)

        let nameLabel = NSTextField(labelWithString: workspace.displayName)
        nameLabel.font = Typography.controlLabel
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.textColor = sidebarAttentionTextColor(attentionStatus, isSelected: isSelected)
        nameLabel.setAccessibilityIdentifier("sidebar-workspace-title-\(workspace.id)")
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        titleRow.addArrangedSubview(statusIndicator)
        titleRow.addArrangedSubview(nameLabel)
        if let warningSummary = host.deviceModel.workspaceRuntimeStatusByID[workspace.id]?.warningSummary {
            let warningIcon = NSImageView()
            warningIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Status warning")
            warningIcon.contentTintColor = sidebarFailedIndicatorColor()
            warningIcon.toolTip = warningSummary
            warningIcon.translatesAutoresizingMaskIntoConstraints = false
            warningIcon.widthAnchor.constraint(equalToConstant: 11).isActive = true
            warningIcon.heightAnchor.constraint(equalToConstant: 11).isActive = true
            titleRow.addArrangedSubview(warningIcon)
        }
        let gearSpacer = NSView()
        gearSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleRow.addArrangedSubview(gearSpacer)
        // A marked row carries no controls: opening settings for, or expanding, a workspace that is being
        // deleted are interactions the row refuses.
        if rowState.isInteractive {
            let settingsButton = host.sidebarRowIconButton(
                symbol: "gearshape", tooltip: "Workspace settings for \(workspace.displayName)",
                action: #selector(AppKitController.showWorkspaceSettings(_:)))
            settingsButton.identifier = NSUserInterfaceItemIdentifier(workspace.id)
            settingsButton.setAccessibilityIdentifier("sidebar-workspace-settings-\(workspace.id)")
            titleRow.addArrangedSubview(settingsButton)
            // A workspace with no runtime targets has nothing to expand, so it carries no chevron.
            if !runtimeTargetItems(workspaceID: workspace.id).isEmpty {
                let isExpanded = isWorkspaceExpanded(workspace.id)
                let chevron = host.sidebarRowChevronButton(
                    expanded: isExpanded, tooltip: isExpanded ? "Collapse \(workspace.displayName)" : "Expand \(workspace.displayName)",
                    action: #selector(AppKitController.toggleSidebarWorkspaceDisclosure(_:)))
                chevron.identifier = NSUserInterfaceItemIdentifier(workspace.id)
                chevron.setAccessibilityIdentifier("sidebar-workspace-disclosure-\(workspace.id)")
                titleRow.addArrangedSubview(chevron)
            }
        }
        contentStack.addArrangedSubview(titleRow)
        titleRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        cardView.addSubview(contentStack)
        cell.addSubview(cardView)

        NSLayoutConstraint.activate([
            // Indent the card so the workspace reads as nested under its git project header.
            cardView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: Self.workspaceIndent),
            cardView.trailingAnchor.constraint(equalTo: cell.trailingAnchor), cardView.topAnchor.constraint(equalTo: cell.topAnchor, constant: 2),
            cardView.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -2),

            contentStack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 12),
            contentStack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -12),
            contentStack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 5),
            contentStack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -5),
        ])

        return cell
    }

    /// A workspace row reports the highest-attention semantic status among its descendant targets.
    private func statusDot(_ status: SidebarAttentionStatus) -> NSView {
        RowPrimitives.compactStatusDot(
            filled: status.usesFilledIndicator, tint: sidebarAttentionColor(status), tooltip: sidebarAttentionDescription(status))
    }

    /// The spinner a workspace row shows in place of its run-state dot while its delete runs, matching the
    /// mini spinning indicator the agent rows use for in-flight work.
    private func deletingProgressIndicator(workspaceID: String) -> NSView {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.toolTip = "Deleting…"
        spinner.setAccessibilityIdentifier("sidebar-workspace-deleting-\(workspaceID)")
        spinner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([spinner.widthAnchor.constraint(equalToConstant: 10), spinner.heightAnchor.constraint(equalToConstant: 10)])
        spinner.startAnimation(nil)
        return spinner
    }

    /// The SF Symbol conveying a runtime target's kind in the sidebar list, matching the
    /// icons the settings sections use (terminal for process-backed rows, globe for
    /// browser sessions, sparkles for coding agents).
    private static func runtimeTargetSymbol(kind: AppKitController.WorkspaceRunShortcutTarget.Kind) -> String {
        switch kind {
        case .browser: return "globe"
        case .process, .window, .missingConfiguredProcess: return "terminal"
        case .agent, .pinnedThread: return "sparkles"
        }
    }

    private func runtimeTargetSymbolColor(item: SidebarRuntimeTargetItem, isSelected: Bool) -> NSColor {
        item.attentionStatus.map { sidebarAttentionTextColor($0, isSelected: isSelected) } ?? sidebarMetadataTextColor(isSelected: isSelected)
    }

    private func runtimeTargetTextColor(item: SidebarRuntimeTargetItem, isSelected: Bool) -> NSColor {
        item.attentionStatus.map { sidebarAttentionTextColor($0, isSelected: isSelected) } ?? sidebarPrimaryTextColor(isSelected: isSelected)
    }

    private func runtimeTargetRowCell(workspace: WorkspaceSummary, item: SidebarRuntimeTargetItem, nestedUnderWorkspace: Bool) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.setAccessibilityIdentifier("sidebar-target-\(workspace.id)-\(item.key)")
        let isWorkspaceSelected = host.selectedWorkspaceID == workspace.id
        let bottomPadding: CGFloat = isWorkspaceSelected && isLastRuntimeTarget(workspaceID: workspace.id, key: item.key) ? 6 : 0

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false

        // The ⌘-number hint leads the row (left of the kind icon), matching the
        // command palette's shortcut-icon-title ordering. Every row carries the fixed-width
        // slot — hints render only on the selected workspace's rows, and reserving the
        // space keeps target rows vertically aligned across workspaces either way.
        let chipSlot = NSView()
        chipSlot.translatesAutoresizingMaskIntoConstraints = false
        chipSlot.widthAnchor.constraint(equalToConstant: Self.runtimeTargetShortcutSlotWidth).isActive = true
        chipSlot.setContentHuggingPriority(.required, for: .horizontal)
        if host.selectedWorkspaceID == workspace.id, let index = item.shortcutIndex {
            let chip = RowPrimitives.sidebarShortcutHint(host.windowShortcutBadgeText(index: index))
            chipSlot.addSubview(chip)
            NSLayoutConstraint.activate([
                chip.trailingAnchor.constraint(equalTo: chipSlot.trailingAnchor), chip.centerYAnchor.constraint(equalTo: chipSlot.centerYAnchor),
            ])
        }
        row.addArrangedSubview(chipSlot)

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: Self.runtimeTargetSymbol(kind: item.kind), accessibilityDescription: nil)?.withSymbolConfiguration(
            .init(pointSize: 10, weight: .medium))
        icon.contentTintColor = runtimeTargetSymbolColor(item: item, isSelected: isWorkspaceSelected)
        icon.toolTip = item.attentionStatus.map(sidebarAttentionDescription)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 12).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 12).isActive = true
        icon.setContentHuggingPriority(.required, for: .horizontal)
        row.addArrangedSubview(icon)

        if let renaming = renamingRuntimeTarget, renaming.workspaceID == workspace.id, renaming.item.key == item.key {
            let editor = NSTextField(string: item.title)
            editor.font = Typography.metadata
            editor.delegate = host
            editor.toolTip = "Press Return to save, Esc to cancel."
            editor.setAccessibilityIdentifier("sidebar-target-rename-input")
            editor.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            renamingRuntimeTargetField = editor
            Task { @MainActor [weak editor] in
                guard let editor else { return }
                editor.window?.makeFirstResponder(editor)
                editor.selectText(nil)
            }
            // The editor is the row's last arranged view (no trailing filler): an editable
            // NSTextField has no intrinsic width, so with a filler present the layout is
            // ambiguous and the editor collapses to a sliver. Alone, it stretches to the
            // row's trailing edge.
            row.addArrangedSubview(editor)
        } else {
            let titleLabel = PressableLabel(labelWithString: item.title)
            // Mirror the row identifier onto the title label. AppKit does not expose an
            // NSTableCellView's own accessibility identifier as a queryable element (only its
            // text/interactive subviews are), so the cell-level id on line ~1147 is invisible to
            // VoiceOver and UI automation; the label carries a findable copy. The press action
            // mirrors `onRowMouseDown`'s runtimeTarget branch below so VoiceOver activation and
            // UI automation's `AXPress` both actually open/focus the target, not just find it.
            titleLabel.setAccessibilityIdentifier("sidebar-target-\(workspace.id)-\(item.key)")
            titleLabel.onAccessibilityPress = { [weak self] in
                guard let self else { return }
                if self.host.selectedWorkspaceID != workspace.id { self.selectWorkspace(workspace) }
                self.host.focusSidebarRuntimeTarget(workspaceID: workspace.id, key: item.key)
            }
            // Name then secondary text, the two-part shape a process row already uses (see the Alerts
            // table's combined column, `AlertsController.alertsCombinedCell`): the name goes semibold once
            // something trails it, so the two halves stay tellable apart at the sidebar's one type size.
            let titleFont = item.detail == nil ? Typography.metadata : Typography.metadataTitle
            titleLabel.font = isFocusMarked(item) ? NSFontManager.shared.convert(titleFont, toHaveTrait: .boldFontMask) : titleFont
            titleLabel.textColor = runtimeTargetTextColor(item: item, isSelected: isWorkspaceSelected)
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(titleLabel)

            // A row whose terminal reported a title trails it as dimmed secondary text. It compresses
            // before the name does, so a long title never squeezes out what the row is.
            if let detail = item.detail {
                let detailLabel = NSTextField(labelWithString: detail)
                detailLabel.font = Typography.metadata
                detailLabel.textColor = sidebarMetadataTextColor(isSelected: isWorkspaceSelected)
                detailLabel.lineBreakMode = .byTruncatingTail
                detailLabel.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
                detailLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
                row.addArrangedSubview(detailLabel)
            }

            row.addArrangedSubview(NSView())

            if item.hasBrief {
                let briefGlyph = NSImageView()
                briefGlyph.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: "Has brief")?.withSymbolConfiguration(
                    .init(pointSize: 11, weight: .regular))
                briefGlyph.contentTintColor = Theme.mutedSecondary
                briefGlyph.setAccessibilityLabel("Has brief")
                briefGlyph.setContentHuggingPriority(.required, for: .horizontal)
                briefGlyph.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(briefGlyph)
            }

            if item.pinID != nil {
                let pinGlyph = NSImageView()
                pinGlyph.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned")?.withSymbolConfiguration(
                    .init(pointSize: 10, weight: .regular))
                pinGlyph.contentTintColor = Theme.mutedSecondary
                pinGlyph.setAccessibilityLabel("Pinned")
                pinGlyph.setContentHuggingPriority(.required, for: .horizontal)
                pinGlyph.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(pinGlyph)
            }
        }

        if isFocusMarked(item) {
            // Inset within the selected-workspace region (which starts at the workspace indent for a git
            // project) so the fill reads as a row inside it, not a second region.
            let fill = NSView()
            fill.translatesAutoresizingMaskIntoConstraints = false
            fill.wantsLayer = true
            fill.layer?.cornerRadius = 5
            bindAppearanceReactiveLayer(fill) { [weak self] view in view.layer?.backgroundColor = self?.sidebarFocusedRowFillColor().cgColor }
            cell.addSubview(fill)
            NSLayoutConstraint.activate([
                fill.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: (nestedUnderWorkspace ? Self.workspaceIndent : 0) + 6),
                fill.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6), fill.topAnchor.constraint(equalTo: cell.topAnchor),
                fill.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -bottomPadding),
            ])
        }

        cell.addSubview(row)
        NSLayoutConstraint.activate([
            // Indent the target row one level below its owner so it reads as nested: two levels in
            // under a git workspace (project → workspace → target), one level in under a non-git
            // project (project → target), whose project row stands in for the missing workspace level.
            row.leadingAnchor.constraint(
                equalTo: cell.leadingAnchor, constant: nestedUnderWorkspace ? Self.workspaceIndent * 2 : Self.workspaceIndent),
            row.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10), row.topAnchor.constraint(equalTo: cell.topAnchor),
            row.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -bottomPadding),
        ])
        return cell
    }

    private func isLastRuntimeTarget(workspaceID: String, key: String) -> Bool { runtimeTargetItems(workspaceID: workspaceID).last?.key == key }

    /// Context payload carried on runtime-target menu items so the action selectors can
    /// recover the clicked target without re-deriving it from the outline row.
    private final class RuntimeTargetMenuContext: NSObject {
        let workspaceID: String
        let item: SidebarRuntimeTargetItem
        init(workspaceID: String, item: SidebarRuntimeTargetItem) {
            self.workspaceID = workspaceID
            self.item = item
        }
    }

    func menuForRow(_ row: Int) -> NSMenu? {
        guard let ref = host.outlineView.item(atRow: row) as? OutlineItemRef else { return nil }
        switch ref.item {
        case .runtimeTarget(_, let workspace, let item): return runtimeTargetMenu(workspace: workspace, item: item)
        // A row marked as deleting offers no actions: everything in the menu targets a workspace that is
        // being removed, and the delete already running is the one thing happening to it.
        case .workspace(_, let workspace): return workspaceRowState(workspace.id).isInteractive ? workspaceContextMenu(workspace: workspace) : nil
        // A non-git project's row stands in for its single workspace, so its right-click menu offers
        // the same workspace actions, resolved to that lone visible workspace — and offers none at all
        // once that workspace is marked as deleting, on the same terms as a `.workspace` row.
        case .project(let project) where !project.isGitRepo:
            guard let workspace = nonGitProjectTargetWorkspace(project), projectRowState(project).isInteractive else { return nil }
            return workspaceContextMenu(workspace: workspace)
        default: return nil
        }
    }

    /// Right-click menu for a sidebar workspace row (and the standin row of a non-git project):
    /// lifecycle controls gated on run state, path actions, and Hide. Lifecycle/Hide items carry the
    /// workspace id and path actions carry the directory in `identifier.rawValue`. Reveal also carries
    /// the workspace id so it resolves remote/local state against the clicked row, not the selection.
    private func workspaceContextMenu(workspace: WorkspaceSummary) -> NSMenu {
        let menu = NSMenu()
        // The menu keeps its shape while the owning device is unreachable — the same items in the same
        // order — and disables only the ones that need its daemon, so lifecycle, Hide and Delete read
        // as temporarily unavailable rather than silently disappearing mid-outage. Auto-enabling is off
        // so those decisions are the menu's own rather than AppKit's responder-chain guess.
        menu.autoenablesItems = false
        let daemonActionsEnabled = host.deviceAcceptsDaemonActions(forWorkspaceID: workspace.id)
        // The home workspace has no lifecycle of its own: it is marked running by whatever ad hoc
        // terminal a user opens against it and stops again when the last one exits, so Start/Restart/Stop
        // would control nothing. It also has no Editor (its directory is the whole home tree, with no
        // ignore rules to bound a file list) and no Delete (it is not a project the user added, and
        // removing it is not on offer). Hide is the one way it leaves the sidebar.
        let isHomeWorkspace = workspace.projectKind == .home
        func addItem(
            _ title: String, symbol: String, target: AnyObject, action: Selector, identifier: String, representedObject: Any? = nil,
            isEnabled: Bool = true
        ) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = target
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.identifier = NSUserInterfaceItemIdentifier(identifier)
            item.representedObject = representedObject
            item.isEnabled = isEnabled
            menu.addItem(item)
        }
        if !isHomeWorkspace {
            // `isRunning` alone hides Start exactly when ad hoc or agent runtime made it true but a configured
            // process is still missing (see `workspaceLifecycleControlsOfferStart`); Start is offered
            // alongside Restart/Stop in that state instead of being replaced by them.
            let missingConfiguredProcessCount = host.deviceModel.workspaceRuntimeStatusByID[workspace.id]?.missingConfiguredProcessCount ?? 0
            if AppKitController.workspaceLifecycleControlsOfferStart(
                projectKind: workspace.projectKind, isRunning: workspace.isRunning, missingConfiguredProcessCount: missingConfiguredProcessCount)
            {
                addItem(
                    "Start", symbol: "play", target: self, action: #selector(startWorkspaceMenuItem(_:)), identifier: workspace.id,
                    isEnabled: daemonActionsEnabled)
            }
            if workspace.isRunning {
                addItem(
                    "Restart", symbol: "arrow.clockwise", target: self, action: #selector(restartWorkspaceMenuItem(_:)), identifier: workspace.id,
                    isEnabled: daemonActionsEnabled)
                addItem(
                    "Stop", symbol: "stop", target: self, action: #selector(stopWorkspaceMenuItem(_:)), identifier: workspace.id,
                    isEnabled: daemonActionsEnabled)
            }
            menu.addItem(.separator())
            // Not gated on `daemonActionsEnabled`: routes through the same editor-preference dispatch as
            // every other "open editor" action (⌘⌥E, the workspace detail's editor button), which for the
            // built-in default opens/focuses/retargets the singleton Editor window unconditionally, with no
            // session or process to start on the workspace's daemon.
            addItem(
                "Open in Editor", symbol: "macwindow.badge.plus", target: self, action: #selector(openWorkspaceInEditorMenuItem(_:)),
                identifier: workspace.id)
            menu.addItem(.separator())
        }
        addItem("Copy path", symbol: "doc.on.doc", target: host, action: #selector(AppKitController.copyDirectoryPath(_:)), identifier: workspace.dir)
        // Reveal in Finder needs a path on this Mac, so it is offered only for local-device workspaces.
        if host.isLocalWorkspace(workspace) {
            addItem(
                "Reveal in Finder", symbol: "folder", target: host, action: #selector(AppKitController.revealDirectoryInFinder(_:)),
                identifier: workspace.dir,
                representedObject: AppKitController.WorkspacePathActionContext(workspaceID: workspace.id, path: workspace.dir))
        }
        menu.addItem(.separator())
        // Hide writes the workspace's hidden flag, which lives on its daemon, so it is a daemon action.
        addItem(
            "Hide", symbol: "eye.slash", target: self, action: #selector(hideWorkspaceMenuItem(_:)), identifier: workspace.id,
            isEnabled: daemonActionsEnabled)
        if !isHomeWorkspace {
            // Delete is destructive (it removes the git worktree and the workspace), so it sits last, below the separator, and
            // routes through the same confirmation the detail ⋯ overflow menu uses.
            addItem(
                "Delete…", symbol: "trash", target: self, action: #selector(deleteWorkspaceMenuItem(_:)), identifier: workspace.id,
                isEnabled: daemonActionsEnabled)
        }
        return menu
    }

    @objc private func startWorkspaceMenuItem(_ sender: NSMenuItem) {
        guard let id = sender.identifier?.rawValue else { return }
        host.launchWorkspace(id: id)
    }

    @objc private func restartWorkspaceMenuItem(_ sender: NSMenuItem) {
        guard let id = sender.identifier?.rawValue else { return }
        host.restartWorkspace(id: id)
    }

    @objc private func stopWorkspaceMenuItem(_ sender: NSMenuItem) {
        guard let id = sender.identifier?.rawValue else { return }
        host.stopWorkspace(id: id)
    }

    @objc private func hideWorkspaceMenuItem(_ sender: NSMenuItem) {
        guard let id = sender.identifier?.rawValue else { return }
        host.workspaceVisibility.hideWorkspace(workspaceID: id)
    }

    @objc private func openWorkspaceInEditorMenuItem(_ sender: NSMenuItem) {
        guard let id = sender.identifier?.rawValue else { return }
        host.openWorkspaceEditor(workspaceID: id)
    }

    @objc private func deleteWorkspaceMenuItem(_ sender: NSMenuItem) {
        guard let id = sender.identifier?.rawValue else { return }
        host.deleteWorkspace(id: id)
    }

    private func runtimeTargetMenu(workspace: WorkspaceSummary, item: SidebarRuntimeTargetItem) -> NSMenu {
        let context = RuntimeTargetMenuContext(workspaceID: workspace.id, item: item)
        let menu = NSMenu()
        // Same rule as the workspace menu: the items stay listed while the owning device is
        // unreachable, and the ones that need its daemon are disabled instead of removed.
        menu.autoenablesItems = false
        let daemonActionsEnabled = host.deviceAcceptsDaemonActions(forWorkspaceID: workspace.id)
        func addItem(_ title: String, symbol: String, action: Selector?, isEnabled: Bool = true) {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
            menuItem.target = action == nil ? nil : self
            menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            menuItem.representedObject = context
            menuItem.isEnabled = isEnabled && action != nil
            menu.addItem(menuItem)
        }
        if item.canRun { addItem("Start", symbol: "play", action: #selector(startRuntimeTargetMenuItem(_:)), isEnabled: daemonActionsEnabled) }
        if item.canStop { addItem("Stop", symbol: "stop", action: #selector(stopRuntimeTargetMenuItem(_:)), isEnabled: daemonActionsEnabled) }
        if item.canRestart {
            addItem("Restart", symbol: "arrow.clockwise", action: #selector(restartRuntimeTargetMenuItem(_:)), isEnabled: daemonActionsEnabled)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        // Rename writes the new name through the daemon (a session rename command or a workspace
        // config edit), so it is a daemon action too.
        addItem("Rename", symbol: "pencil", action: #selector(renameRuntimeTargetMenuItem(_:)), isEnabled: daemonActionsEnabled)
        switch Self.pinMenuState(item: item) {
        case .pin(let unavailableReason):
            let pinMenuItem = NSMenuItem(title: "Pin…", action: #selector(pinRuntimeTargetMenuItem(_:)), keyEquivalent: "")
            pinMenuItem.target = self
            pinMenuItem.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
            pinMenuItem.representedObject = context
            pinMenuItem.isEnabled = daemonActionsEnabled && unavailableReason == nil
            if let unavailableReason {
                // `NSMenuItem.subtitle` needs macOS 14.4 and the target is 14, so the reason is a second
                // line of the attributed title.
                let title = NSMutableAttributedString(
                    string: "Pin…", attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.disabledControlTextColor])
                title.append(
                    NSAttributedString(
                        string: "\n\(unavailableReason.message)",
                        attributes: [.font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
                pinMenuItem.attributedTitle = title
            }
            menu.addItem(pinMenuItem)
        case .unpin: addItem("Unpin", symbol: "pin.slash", action: #selector(unpinRuntimeTargetMenuItem(_:)), isEnabled: daemonActionsEnabled)
        case nil: break
        }
        // A not-running pin has no session to move into a window.
        if item.kind != .browser && item.kind != .pinnedThread {
            // Only session-backed targets can move into a panel window; a target that
            // hasn't started yet keeps the item visible but disabled for discoverability.
            // Moving an already-open session into a window is client-side, so an outage does not
            // disable it — the pane it opens carries its own disconnected state. A session that is
            // not open in a pane is the other operation: it would install a fresh pane against the
            // device's daemon, so it follows the same rule the open chokepoint enforces rather than
            // being offered and then refused.
            let sessionIsOpenInAPane = item.sessionID.map { host.panelCoordinator.placement(forSessionID: $0) != nil } ?? false
            addItem(
                "Open in New Window", symbol: "macwindow.badge.plus",
                action: item.sessionID == nil ? nil : #selector(openRuntimeTargetInNewWindowMenuItem(_:)),
                isEnabled: TerminalPaneService.canOpenOrFocusTerminalPane(
                    hasExistingPane: sessionIsOpenInAPane, deviceAcceptsDaemonActions: daemonActionsEnabled))
        }
        // Come Back Later marks this row on its device. No glyph sits on the row itself: the mark shows
        // as an Alerts entry.
        if let comeBackLater = item.comeBackLater {
            menu.addItem(.separator())
            let menuItem = ComeBackLaterToggle.menuItem(
                comeBackLater, shortcut: nil, isEnabled: daemonActionsEnabled, target: self,
                action: #selector(toggleRuntimeTargetComeBackLaterMenuItem(_:)))
            menuItem.representedObject = context
            menu.addItem(menuItem)
        }
        // Only offered while the row carries at least one undismissed alert (an exit, an agent
        // waiting/done, a bell, a mark); dismissing it has exactly the effect dismissing it from the Alerts
        // pane does. The device records the dismissal, so it is a daemon action like the rest.
        if !item.undismissedAttentionIDs.isEmpty {
            menu.addItem(.separator())
            addItem(
                "Dismiss Alert", symbol: "checkmark.circle", action: #selector(dismissRuntimeTargetAlertMenuItem(_:)), isEnabled: daemonActionsEnabled
            )
        }
        return menu
    }

    @objc private func openRuntimeTargetInNewWindowMenuItem(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? RuntimeTargetMenuContext else { return }
        host.openSidebarRuntimeTargetInNewWindow(workspaceID: context.workspaceID, item: context.item)
    }

    @objc private func startRuntimeTargetMenuItem(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? RuntimeTargetMenuContext else { return }
        host.startSidebarRuntimeTarget(workspaceID: context.workspaceID, item: context.item)
    }

    @objc private func stopRuntimeTargetMenuItem(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? RuntimeTargetMenuContext else { return }
        host.stopSidebarRuntimeTarget(workspaceID: context.workspaceID, item: context.item)
    }

    @objc private func restartRuntimeTargetMenuItem(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? RuntimeTargetMenuContext else { return }
        host.restartSidebarRuntimeTarget(workspaceID: context.workspaceID, item: context.item)
    }

    @objc private func renameRuntimeTargetMenuItem(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? RuntimeTargetMenuContext else { return }
        renamingRuntimeTarget = (context.workspaceID, context.item, .rename)
        reloadRuntimeTargetRow(workspaceID: context.workspaceID, key: context.item.key)
    }

    /// Opens the inline name editor prefilled with the row's current name; Return pins under the typed name.
    @objc private func pinRuntimeTargetMenuItem(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? RuntimeTargetMenuContext else { return }
        renamingRuntimeTarget = (context.workspaceID, context.item, .pin)
        reloadRuntimeTargetRow(workspaceID: context.workspaceID, key: context.item.key)
    }

    @objc private func unpinRuntimeTargetMenuItem(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? RuntimeTargetMenuContext else { return }
        host.unpinSidebarRuntimeTarget(workspaceID: context.workspaceID, item: context.item)
    }

    enum PinMenuState: Equatable {
        /// The item to pin the row, disabled with the reason when it cannot be pinned yet.
        case pin(unavailableReason: SpacesDeviceAgentPinUnavailableReason?)
        case unpin
    }

    /// Which pin item a row's menu carries: Pin on an unpinned agent row, Unpin on any pinned row (running
    /// or not), nothing on rows that are not agents.
    nonisolated static func pinMenuState(item: SidebarRuntimeTargetItem) -> PinMenuState? {
        if item.pinID != nil { return .unpin }
        guard item.kind == .agent, item.agentID != nil else { return nil }
        return .pin(unavailableReason: item.pinUnavailableReason)
    }

    @objc private func toggleRuntimeTargetComeBackLaterMenuItem(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? RuntimeTargetMenuContext else { return }
        host.toggleSidebarRuntimeTargetComeBackLater(workspaceID: context.workspaceID, item: context.item)
    }

    @objc private func dismissRuntimeTargetAlertMenuItem(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? RuntimeTargetMenuContext else { return }
        host.dismissSidebarRuntimeTargetAlerts(item: context.item)
    }

    func cancelRuntimeTargetRename() {
        guard let renaming = renamingRuntimeTarget else { return }
        renamingRuntimeTarget = nil
        renamingRuntimeTargetField = nil
        reloadRuntimeTargetRow(workspaceID: renaming.workspaceID, key: renaming.item.key)
    }

    func commitRuntimeTargetRename(newTitle: String) {
        guard let renaming = renamingRuntimeTarget else { return }
        renamingRuntimeTarget = nil
        renamingRuntimeTargetField = nil
        reloadRuntimeTargetRow(workspaceID: renaming.workspaceID, key: renaming.item.key)
        switch renaming.purpose {
        case .rename: host.commitSidebarRuntimeTargetRename(workspaceID: renaming.workspaceID, item: renaming.item, newTitle: newTitle)
        case .pin: host.pinSidebarAgent(workspaceID: renaming.workspaceID, item: renaming.item, name: newTitle)
        }
    }

    private func reloadRuntimeTargetRow(workspaceID: String, key: String) {
        for row in 0..<host.outlineView.numberOfRows {
            guard let ref = host.outlineView.item(atRow: row) as? OutlineItemRef, case .runtimeTarget(_, let workspace, let item) = ref.item,
                workspace.id == workspaceID, item.key == key
            else { continue }
            host.outlineView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
            return
        }
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let ref = item as? OutlineItemRef else { return 24 }
        switch ref.item {
        case .device: return 30
        case .project(let project):
            let isSelected = project.isGitRepo ? host.selectedWorkspaceID == nil : host.selectedWorkspaceID != nil
            return host.selectedProjectID == project.id && isSelected ? 32 : 30
        case .workspace: return 32
        case .emptyProject: return 28
        case .runtimeTarget(_, let workspace, let item):
            return host.selectedWorkspaceID == workspace.id && isLastRuntimeTarget(workspaceID: workspace.id, key: item.key) ? 28 : 22
        }
    }

    func sidebarPanelBackgroundColor() -> NSColor { sidebarThemeColor(light: (248, 247, 241), dark: (15, 21, 23)) }

    func sidebarCardBackgroundColor() -> NSColor {
        let alpha: CGFloat = 0.55
        return sidebarThemeColor(light: (240, 238, 230), dark: (24, 36, 39), alpha: alpha)
    }

    /// Muted neutral fill for the selected workspace region (design V2+V4): a faint ink/white overlay
    /// rather than a teal-tinted card, so the leading teal rail is the only accent.
    func sidebarSelectedCardBackgroundColor() -> NSColor { sidebarThemeColor(light: (0, 0, 0), dark: (255, 255, 255), alpha: 0.06) }

    /// Neutral fill behind the focused terminal's row, brighter than the selected-workspace fill so it
    /// reads as a row within that region. Neutral on purpose: the row keeps its status tint.
    func sidebarFocusedRowFillColor() -> NSColor { sidebarThemeColor(light: (0, 0, 0), dark: (255, 255, 255), alpha: 0.11) }

    /// Teal rail drawn on the leading edge of a selected sidebar row/region — the selection's sole accent.
    /// Matches the focused-pane accent bar so the sidebar and terminal chrome share one accent.
    func sidebarSelectionRailColor() -> NSColor { sidebarThemeColor(light: (15, 122, 118), dark: (89, 219, 205), alpha: 0.9) }

    func sidebarCardBorderColor(isSelected: Bool) -> NSColor {
        if isSelected { return sidebarThemeColor(light: (13, 95, 93), dark: (61, 198, 184), alpha: 0.28) }
        return sidebarThemeColor(light: (213, 216, 211), dark: (48, 67, 70), alpha: 0.72)
    }

    func sidebarPrimaryTextColor(isSelected: Bool) -> NSColor {
        let alpha: CGFloat = isSelected ? 0.96 : 0.92
        return sidebarThemeColor(light: (16, 32, 40), dark: (234, 240, 239), alpha: alpha)
    }

    func sidebarMetadataTextColor(isSelected: Bool) -> NSColor {
        let alpha: CGFloat = isSelected ? 0.88 : 0.82
        return sidebarThemeColor(light: (58, 77, 87), dark: (173, 192, 196), alpha: alpha)
    }

    func sidebarRunningIndicatorColor() -> NSColor { sidebarThemeColor(light: (13, 95, 93), dark: (61, 198, 184), alpha: 0.95) }

    func sidebarFailedIndicatorColor() -> NSColor { Theme.statusFailed }

    /// A device header's tinted caption button. The color is carried by an attributed title because an
    /// `.inline` bezel ignores `contentTintColor` for its title and would draw it gray.
    private func deviceHeaderCaptionButton(title: String, color: NSColor, action: Selector, identifier: String) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .inline
        button.controlSize = .small
        button.attributedTitle = NSAttributedString(string: title, attributes: [.font: Typography.metadataTitle, .foregroundColor: color])
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    func sidebarIdleIndicatorColor() -> NSColor { SidebarAttentionStatus.inactive.indicatorColor }

    func sidebarAttentionColor(_ status: SidebarAttentionStatus) -> NSColor { status.indicatorColor }

    func sidebarAttentionTextColor(_ status: SidebarAttentionStatus, isSelected: Bool) -> NSColor {
        status == .inactive ? sidebarMetadataTextColor(isSelected: isSelected) : sidebarAttentionColor(status)
    }

    func sidebarAttentionDescription(_ status: SidebarAttentionStatus) -> String {
        switch status {
        case .failed: return "Exited"
        case .blocked: return "Blocked"
        case .done: return "Done"
        case .working: return "Working"
        case .inactive: return "Not running"
        }
    }

    func sidebarThemeColor(light: (Int, Int, Int), dark: (Int, Int, Int), alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let source = isDark ? dark : light
            // sRGB, not calibrated/generic RGB: the design values are CSS (sRGB) numbers, and
            // every other surface — Theme tokens and the Ghostty terminal background — renders
            // them as sRGB. Calibrated RGB rendered the same numbers a shade lighter, which made
            // the sidebar visibly mismatch the terminal background.
            return NSColor(srgbRed: CGFloat(source.0) / 255, green: CGFloat(source.1) / 255, blue: CGFloat(source.2) / 255, alpha: alpha)
        }
    }

    @objc private func deviceRetryClicked(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, raw.hasPrefix("retry:") else { return }
        retryDeviceConnection(deviceID: String(raw.dropFirst("retry:".count)))
    }

    /// Whether this device's header offers a recovery button (Reconnect, or Restart for this Mac). The one
    /// place that decides it, consulted both by the header that renders the button and by the action the
    /// button fires, so a visible button always has something to attempt.
    ///
    /// The credential read is deliberately behind the offline check: it touches the paired-device
    /// records and the credential store, and every device row is rebuilt on every outline reload.
    private func deviceSectionOffersRetry(deviceID: String) -> Bool {
        guard let section = deviceSection(id: deviceID), section.loadState.isOffline else { return false }
        let hasCredentials =
            !section.isLocal
            && (host.macPairedDevices().first(where: { $0.id == deviceID }).map(AppKitController.pairedDeviceHasRequiredCredentials) ?? false)
        return Self.deviceSectionOffersRetry(loadState: section.loadState, isLocal: section.isLocal, hasCredentials: hasCredentials)
    }

    /// A remote whose auth token or certificate fingerprint is gone reads "Reconnect required" and is
    /// recovered by pairing it again, not by reconnecting, so it is offered no recovery button — which is
    /// why that state keeps a caption, the only thing left to report it. Pure so the rule is directly
    /// testable.
    nonisolated static func deviceSectionOffersRetry(loadState: SidebarDeviceLoadState, isLocal: Bool, hasCredentials: Bool) -> Bool {
        guard loadState.isOffline else { return false }
        // The local device has no stored credentials of its own; its retry re-runs the sidebar snapshot,
        // which is what re-probes the local daemon.
        return isLocal || hasCredentials
    }

    /// User-initiated recovery for one offline device: the work the reachability watchdog does on its
    /// own cadence, run immediately for this device alone and without waiting out its backoff. The
    /// section returns to `.loading` so the click has visible feedback, and the attempt moves it on to
    /// loaded, or back to offline carrying the reason it failed with this time.
    func retryDeviceConnection(deviceID: String) {
        guard deviceSectionOffersRetry(deviceID: deviceID), let index = host.deviceModel.deviceSections.firstIndex(where: { $0.deviceID == deviceID })
        else { return }
        if host.deviceModel.deviceSections[index].isLocal {
            markDeviceSectionRetrying(deviceID: deviceID, index: index)
            // The local device has no subscription to reopen. Re-running the snapshot is what re-probes
            // the local daemon — the same path the Reload command uses.
            requestSidebarReload()
            return
        }
        guard let record = host.macPairedDevices().first(where: { $0.id == deviceID }) else { return }
        markDeviceSectionRetrying(deviceID: deviceID, index: index)
        // The section has just been put back to "loading…" on the user's behalf. A pull that was already
        // failing when they clicked must not be the thing that answers that click.
        invalidateInFlightRemoteOverviewPulls(deviceID: deviceID)
        remoteOverviewSubscriptions.resetForUserRetry(deviceID: deviceID)?.stop()
        // Both attempts bypass their throttle deliberately: the pull skips the freshness gate and its
        // backoff, and the subscribe skips the backoff, because the user asked for this device
        // specifically.
        startRemoteOverviewPull(record: record, clientApp: SpacesDeviceClient.macOSClientApp(appVersion: AppVersion.short), bypassesBackoff: true)
        refreshRemoteOverviewSubscriptions()
    }

    /// One overview pull for a single remote device, for a poll that needs that device's live status (a
    /// self-update in flight). It clears only this device's backoff, since the poll is asking for this
    /// device specifically, and leaves the section's load state alone, unlike the user's Retry.
    func pullRemoteDeviceOverview(deviceID: String) {
        guard let record = host.macPairedDevices().first(where: { $0.id == deviceID }) else { return }
        startRemoteOverviewPull(record: record, clientApp: SpacesDeviceClient.macOSClientApp(appVersion: AppVersion.short), bypassesBackoff: true)
    }

    private func markDeviceSectionRetrying(deviceID: String, index: Int) {
        DeviceLinkTrace.log(deviceID: deviceID, event: "retry_requested")
        // Reuses the load state a device starts in rather than adding a retrying-specific one: the
        // section genuinely is loading, and a failure arriving from `.loading` re-runs the full offline
        // transition, so the caption picks up the new reason instead of being dropped as a repeat.
        host.deviceModel.deviceSections[index].loadState = .loading
        applySidebarDataChange()
    }

    @objc private func compatibilityActionClicked(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, raw.hasPrefix("compat:") else { return }
        let deviceID = String(raw.dropFirst("compat:".count))
        guard let verdict = host.deviceCompatibility(forDeviceID: deviceID), !verdict.isCompatible else { return }
        host.showCompatibilityBlock(deviceID: deviceID, verdict: verdict, presentation: .userNavigation)
    }

    @objc private func selfUpdateActionClicked(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, raw.hasPrefix("selfupdate:") else { return }
        host.showSelfUpdateBlock(deviceID: String(raw.dropFirst("selfupdate:".count)), presentation: .userNavigation)
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        if host.suppressOutlineSelectionChanges { return }
        let row = host.outlineView.selectedRow
        guard row >= 0, let ref = host.outlineView.item(atRow: row) as? OutlineItemRef else {
            let previousProjectID = host.selectedProjectID
            let previousWorkspaceID = host.selectedWorkspaceID
            host.selectedProjectID = nil
            host.selectedWorkspaceID = nil
            host.showingSettings = false
            if AppKitController.sidebarClearedSelectionPresentsPlaceholder(
                showingAlerts: host.showingAlerts, showingAutomations: host.showingAutomations, showingResources: host.showingResources,
                showingPorts: host.showingPorts, showingUsage: host.showingUsage, showingPrompts: host.showingPrompts,
                showingSessions: host.showingSessions)
            {
                host.showPlaceholder(presentation: .userNavigation)
            }
            updateWorkspaceExpansionForSelection(newWorkspaceID: nil)
            refreshSidebarSelectionRows(
                previousProjectID: previousProjectID, currentProjectID: host.selectedProjectID, previousWorkspaceID: previousWorkspaceID,
                currentWorkspaceID: host.selectedWorkspaceID)
            return
        }
        let item = ref.item
        // Structural rows (devices, empty placeholders) and collapsible git project
        // headers are not selectable detail targets, so deselect and bail. Non-git
        // project rows fall through: they stand in for their single workspace.
        switch item {
        case .device, .emptyProject:
            host.suppressOutlineSelectionChanges = true
            host.outlineView.deselectAll(nil)
            host.suppressOutlineSelectionChanges = false
            return
        case .project(let project) where project.isGitRepo:
            host.suppressOutlineSelectionChanges = true
            host.outlineView.deselectAll(nil)
            host.suppressOutlineSelectionChanges = false
            return
        default: break
        }

        let previousProjectID = host.selectedProjectID
        let previousWorkspaceID = host.selectedWorkspaceID
        host.lastSelectedRow = row
        switch item {
        case .device, .emptyProject, .runtimeTarget: return
        case .project(let project):
            guard let workspace = visibleWorkspaces(projectID: project.id).first else { return }
            host.selectedProjectID = project.id
            // Written before `selectedWorkspaceID` so its `didSet`-triggered row refresh (see that
            // property's doc comment) sees the persisted preference already caught up, in case the
            // cycling row's Workspace-mode fallback is the tier that ends up reading it.
            AppKitController.setClientActiveWorkspaceID(workspace.id)
            host.selectedWorkspaceID = workspace.id
            host.showingSettings = false
            // A non-git project has no workspace row to expand, but a git workspace that was only
            // transiently expanded still needs to collapse now that the selection moved to this project.
            updateWorkspaceExpansionForSelection(newWorkspaceID: workspace.id)
            host.showWorkspaceDetail(project: project, workspace: workspace, presentation: .userNavigation, focusIntent: selectionFocusIntent)
        case .workspace(let project, let workspace):
            host.selectedProjectID = project.id
            // See the ordering comment in the `.project` case above.
            AppKitController.setClientActiveWorkspaceID(workspace.id)
            host.selectedWorkspaceID = workspace.id
            host.showingSettings = false
            updateWorkspaceExpansionForSelection(newWorkspaceID: workspace.id)
            host.showWorkspaceDetail(project: project, workspace: workspace, presentation: .userNavigation, focusIntent: selectionFocusIntent)
        }
        refreshSidebarSelectionRows(
            previousProjectID: previousProjectID, currentProjectID: host.selectedProjectID, previousWorkspaceID: previousWorkspaceID,
            currentWorkspaceID: host.selectedWorkspaceID)
    }

    func refreshSidebarSelectionRows(previousProjectID: String?, currentProjectID: String?, previousWorkspaceID: String?, currentWorkspaceID: String?)
    {
        // Workspace mode's row counts the selected workspace, but every caller here has already
        // assigned `host.selectedWorkspaceID` before calling in, so that setter's own `didSet` has
        // already told the row about the change (see the doc comment on `selectedWorkspaceID` in
        // AppKitController); this function only reloads the outline rows whose chrome (selection
        // highlight, the ⌘-number shortcut chips) depends on which project/workspace is selected.
        var rowsToReload = IndexSet()
        if let previousProjectID, let previousRow = rowIndex(forProjectID: previousProjectID) { rowsToReload.insert(previousRow) }
        if let currentProjectID, let currentRow = rowIndex(forProjectID: currentProjectID) { rowsToReload.insert(currentRow) }
        if let previousWorkspaceID, let previousRow = rowIndex(forWorkspaceID: previousWorkspaceID) { rowsToReload.insert(previousRow) }
        if let currentWorkspaceID, let currentRow = rowIndex(forWorkspaceID: currentWorkspaceID) { rowsToReload.insert(currentRow) }
        // The ⌘-number shortcut chips only render on the selected workspace's target
        // rows, so the outgoing and incoming workspaces' target lists reload too.
        for workspaceID in [previousWorkspaceID, currentWorkspaceID].compactMap({ $0 }) where previousWorkspaceID != currentWorkspaceID {
            for row in 0..<host.outlineView.numberOfRows {
                guard let ref = host.outlineView.item(atRow: row) as? OutlineItemRef, case .runtimeTarget(_, let workspace, _) = ref.item,
                    workspace.id == workspaceID
                else { continue }
                rowsToReload.insert(row)
            }
        }
        guard !rowsToReload.isEmpty else { return }
        host.outlineView.noteHeightOfRows(withIndexesChanged: rowsToReload)
        host.outlineView.reloadData(forRowIndexes: rowsToReload, columnIndexes: IndexSet(integer: 0))
        host.outlineView.needsDisplay = true
    }

    private func rowIndex(forWorkspaceID workspaceID: String) -> Int? {
        for row in 0..<host.outlineView.numberOfRows {
            guard let ref = host.outlineView.item(atRow: row) as? OutlineItemRef else { continue }
            if case .workspace(_, let workspace) = ref.item, workspace.id == workspaceID { return row }
        }
        return nil
    }

    private func rowIndex(forProjectID projectID: String) -> Int? {
        for row in 0..<host.outlineView.numberOfRows {
            guard let ref = host.outlineView.item(atRow: row) as? OutlineItemRef else { continue }
            if case .project(let project) = ref.item, project.id == projectID { return row }
        }
        return nil
    }

    private func rowIndex(forDeviceID deviceID: String) -> Int? {
        for row in 0..<host.outlineView.numberOfRows {
            guard let ref = host.outlineView.item(atRow: row) as? OutlineItemRef else { continue }
            if case .device(let id) = ref.item, id == deviceID { return row }
        }
        return nil
    }

    private func selectedWorkspaceHighlight(in outlineView: NSOutlineView) -> (frame: NSRect, rail: NSColor)? {
        guard let selectedWorkspaceID = host.selectedWorkspaceID else { return nil }

        var firstRow: Int?
        var lastRow: Int?
        var leadingInset: CGFloat = 0

        for row in 0..<outlineView.numberOfRows {
            guard let ref = outlineView.item(atRow: row) as? OutlineItemRef else { continue }
            switch ref.item {
            case .workspace(let project, let workspace) where workspace.id == selectedWorkspaceID:
                firstRow = row
                lastRow = row
                leadingInset = project.isGitRepo ? Self.workspaceIndent : 0
            case .project(let project) where !project.isGitRepo:
                guard let workspace = visibleWorkspaces(projectID: project.id).first, workspace.id == selectedWorkspaceID else { continue }
                firstRow = row
                lastRow = row
                leadingInset = 0
            case .runtimeTarget(_, let workspace, _) where workspace.id == selectedWorkspaceID && firstRow != nil: lastRow = row
            default: if firstRow != nil { break }
            }
        }

        guard let firstRow, let lastRow else { return nil }
        let firstFrame = outlineView.rect(ofRow: firstRow)
        let lastFrame = outlineView.rect(ofRow: lastRow)
        let verticalFrame = NSUnionRect(firstFrame, lastFrame).insetBy(dx: 0, dy: 2)
        guard verticalFrame.height > 0 else { return nil }
        let highlightFrame = NSRect(
            x: leadingInset, y: verticalFrame.minY, width: max(0, outlineView.bounds.width - leadingInset), height: verticalFrame.height)
        return (highlightFrame, sidebarSelectionRailColor())
    }

    func toggleProjectExpanded(projectID: String) {
        guard let row = rowIndex(forProjectID: projectID), let item = host.outlineView.item(atRow: row) else { return }
        // true when currently expanded (want to collapse); false when currently collapsed (want to expand).
        // Uses in-memory state instead of isItemExpanded, which may be unreliable when the outline
        // cell is hidden by indentationPerLevel = 0.
        let isCollapsed = !(project(id: projectID)?.isCollapsed ?? false)
        let previousProjectID = host.selectedProjectID
        let previousWorkspaceID = host.selectedWorkspaceID
        do {
            let deviceID = project(id: projectID)?.deviceID ?? host.deviceModel.localDeviceID
            try host.clientDatabase().setProjectCollapsed(deviceID: deviceID, projectID: projectID, isCollapsed: isCollapsed)
            updateProjectCollapsedStateInMemory(projectID: projectID, isCollapsed: isCollapsed)
        } catch {
            host.showError(error)
            return
        }
        if isCollapsed {
            host.outlineView.collapseItem(item)
        } else {
            // Reveal the project's workspace rows but keep each workspace collapsed until
            // expanded or selected; a non-git project's children are its runtime targets directly.
            host.outlineView.expandItem(item)
            applyWorkspaceExpansionState(inProject: projectID)
        }
        // Collapsing a git project hides its selected workspace row, so the selection must clear.
        // A non-git project's own row stays visible (only its runtime targets hide), so it stays selected.
        if isCollapsed, let selectedWorkspaceID = host.selectedWorkspaceID, let (project, _) = findWorkspace(id: selectedWorkspaceID),
            project.id == projectID, project.isGitRepo
        {
            host.selectedWorkspaceID = nil
            host.selectedProjectID = nil
            host.lastSelectedRow = -1
            host.suppressOutlineSelectionChanges = true
            host.outlineView.deselectAll(nil)
            host.suppressOutlineSelectionChanges = false
            host.refreshSelection()
            refreshSidebarSelectionRows(
                previousProjectID: previousProjectID, currentProjectID: nil, previousWorkspaceID: previousWorkspaceID, currentWorkspaceID: nil)
        }
        host.outlineView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
    }

    func applySidebarProjectExpansionState() {
        if showsDeviceHeaders {
            for section in host.deviceModel.deviceSections {
                guard let row = rowIndex(forDeviceID: section.deviceID), let item = host.outlineView.item(atRow: row) else { continue }
                host.outlineView.expandItem(item)
            }
        }
        // Drop expansion state for workspaces that no longer exist.
        let visibleWorkspaceIDs = Set(host.deviceModel.projects.flatMap { visibleWorkspaces(projectID: $0.id).map(\.id) })
        pinnedWorkspaceIDs.formIntersection(visibleWorkspaceIDs)
        if let transient = transientlyExpandedWorkspaceID, !visibleWorkspaceIDs.contains(transient) { transientlyExpandedWorkspaceID = nil }
        for project in host.deviceModel.projects {
            guard let row = rowIndex(forProjectID: project.id), let item = host.outlineView.item(atRow: row) else { continue }
            guard !project.isCollapsed else {
                host.outlineView.collapseItem(item)
                continue
            }
            // Reveal the project's rows but leave each workspace collapsed until expanded or
            // selected; a non-git project's children are its runtime targets, so this shows them.
            host.outlineView.expandItem(item)
            applyWorkspaceExpansionState(inProject: project.id)
        }
    }

    /// Whether a workspace's runtime-target list should be shown: pinned open by an explicit
    /// mouse interaction, or expanded transiently because it is the current arrow-key selection. A row
    /// marked as deleting shows none, without clearing either piece of state, so a failed delete restores
    /// exactly what the user had open.
    private func isWorkspaceExpanded(_ workspaceID: String) -> Bool {
        guard workspaceRowState(workspaceID).listsRuntimeTargetChildren else { return false }
        return pinnedWorkspaceIDs.contains(workspaceID) || transientlyExpandedWorkspaceID == workspaceID
    }

    /// Marks a workspace as explicitly pinned open in response to a mouse interaction (clicking
    /// its row or one of its target rows), so it stays expanded after the selection moves away.
    /// A workspace with no runtime targets has nothing to expand and is left unpinned.
    private func pinWorkspaceOpen(_ workspaceID: String) {
        guard !runtimeTargetItems(workspaceID: workspaceID).isEmpty else { return }
        pinnedWorkspaceIDs.insert(workspaceID)
        if transientlyExpandedWorkspaceID == workspaceID { transientlyExpandedWorkspaceID = nil }
    }

    /// Applies each workspace row's expanded/collapsed state for a git project. A non-git
    /// project has no workspace rows (its project row stands in for its single workspace),
    /// so there is nothing to apply.
    private func applyWorkspaceExpansionState(inProject projectID: String) {
        guard project(id: projectID)?.isGitRepo == true else { return }
        for workspace in visibleWorkspaces(projectID: projectID) {
            guard let row = rowIndex(forWorkspaceID: workspace.id), let item = host.outlineView.item(atRow: row) else { continue }
            if isWorkspaceExpanded(workspace.id) { host.outlineView.expandItem(item) } else { host.outlineView.collapseItem(item) }
        }
    }

    /// Toggles a workspace's runtime-target list from its disclosure chevron. Expanding pins the
    /// workspace open so it survives losing the selection; collapsing removes both the pin and any
    /// transient expansion, so even the selected workspace stays collapsed until it is expanded again.
    func toggleWorkspaceExpanded(workspaceID: String) {
        guard let row = rowIndex(forWorkspaceID: workspaceID), let item = host.outlineView.item(atRow: row) else { return }
        if isWorkspaceExpanded(workspaceID) {
            pinnedWorkspaceIDs.remove(workspaceID)
            if transientlyExpandedWorkspaceID == workspaceID { transientlyExpandedWorkspaceID = nil }
            host.outlineView.collapseItem(item)
        } else {
            pinnedWorkspaceIDs.insert(workspaceID)
            host.outlineView.expandItem(item)
        }
        host.outlineView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
    }

    /// Reconciles workspace expansion when the selection moves. The newly selected workspace is
    /// expanded transiently unless it was already pinned open by a mouse click; the workspace that
    /// was previously expanded only transiently collapses. Pinned workspaces are untouched, so a
    /// clicked workspace stays open while arrow-key navigation only previews. Collapsing the old
    /// row first keeps the new workspace's row lookup accurate as rows shift.
    private func updateWorkspaceExpansionForSelection(newWorkspaceID: String?) {
        let previousTransient = transientlyExpandedWorkspaceID
        let newTransient: String? = {
            guard let newWorkspaceID, !pinnedWorkspaceIDs.contains(newWorkspaceID) else { return nil }
            return newWorkspaceID
        }()
        transientlyExpandedWorkspaceID = newTransient

        if let previousTransient, previousTransient != newTransient, !pinnedWorkspaceIDs.contains(previousTransient),
            let row = rowIndex(forWorkspaceID: previousTransient), let item = host.outlineView.item(atRow: row)
        {
            host.outlineView.collapseItem(item)
            host.outlineView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
        }
        if let newWorkspaceID, isWorkspaceExpanded(newWorkspaceID), !runtimeTargetItems(workspaceID: newWorkspaceID).isEmpty,
            let row = rowIndex(forWorkspaceID: newWorkspaceID), let item = host.outlineView.item(atRow: row)
        {
            host.outlineView.expandItem(item)
            host.outlineView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
        }
    }

    private func updateProjectCollapsedStateInMemory(projectID: String, isCollapsed: Bool) {
        guard let index = host.deviceModel.projects.firstIndex(where: { $0.id == projectID }) else { return }
        let project = host.deviceModel.projects[index]
        host.deviceModel.projects[index] = ProjectSummary(
            id: project.id, name: project.name, dir: project.dir, isGitRepo: project.isGitRepo, defaultBranch: project.defaultBranch,
            kind: project.kind, isHidden: project.isHidden, isCollapsed: isCollapsed, deviceID: project.deviceID)
    }

    /// Update the Alerts sidebar row badge with the current attention item count.
    func updateAlertsSidebarBadge() {
        let totalCount = host.alerts.alertsAttentionCount()
        if let badge = alertsRowBadge {
            badge.stringValue = "\(totalCount)"
            badge.isHidden = totalCount == 0
        }
        NSApp.dockTile.badgeLabel = totalCount == 0 ? nil : "\(totalCount)"
        NSApp.dockTile.display()
        // The automations row's running-run count and children track the same overview changes as the alerts
        // badge, so refresh them here to cover every sidebar-refresh path in one place.
        updateAutomationsSidebarRow()
    }

    func makeAutomationsSidebarRow() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setAccessibilityIdentifier("sidebar-automations")

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "Automations")?.withSymbolConfiguration(
            .init(pointSize: 11, weight: .medium))
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: "Automations")
        titleLabel.font = Typography.controlLabel
        titleLabel.textColor = .labelColor

        let badge = NSTextField(labelWithString: "")
        badge.font = Typography.monoBadgeStrong
        badge.textColor = sidebarRunningIndicatorColor()
        badge.alignment = .right
        badge.isBordered = false
        badge.isEditable = false
        badge.drawsBackground = false
        badge.isHidden = true
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        automationsRowBadge = badge

        let header = NSStackView(views: [icon, titleLabel, NSView(), badge, makeSidebarBadgeTrailingSlot()])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        header.wantsLayer = true
        header.layer?.cornerRadius = UIRadius.regular
        header.translatesAutoresizingMaskIntoConstraints = false
        automationsHeaderStack = header
        // The whole row opens Automations.
        let click = NSClickGestureRecognizer(target: host, action: #selector(AppKitController.automationsRowClicked))
        header.addGestureRecognizer(click)

        container.addSubview(header)
        // Selection rail: same squared teal bar as the Alerts row, on the container's leading edge and
        // spanning only the header — the expanded running-run children are navigation shortcuts, not part
        // of the selected surface.
        let rail = NSView()
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.wantsLayer = true
        rail.isHidden = true
        container.addSubview(rail)
        automationsRowRail = rail
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor), header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor), header.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            rail.leadingAnchor.constraint(equalTo: container.leadingAnchor), rail.widthAnchor.constraint(equalToConstant: 2),
            rail.topAnchor.constraint(equalTo: header.topAnchor), rail.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])
        automationsRowContainer = container

        updateAutomationsSidebarRow()
        return container
    }

    /// Refreshes the automations row's running-run count badge across reachable devices.
    func updateAutomationsSidebarRow() {
        guard automationsRowContainer != nil else { return }
        let runningCount = AutomationsViewModel.runningRunCount(from: host.automationDeviceInputs())
        if let badge = automationsRowBadge {
            badge.stringValue = "\(runningCount)"
            badge.isHidden = runningCount == 0
        }
        updateAutomationsRowAppearance()
    }

    func updateAutomationsRowAppearance() {
        guard let header = automationsHeaderStack else { return }
        // Selection reads from the leading teal rail alone, matching the Alerts row — no fill/border.
        header.layer?.borderWidth = 0
        header.layer?.backgroundColor = NSColor.clear.cgColor
        automationsRowRail?.isHidden = !host.showingAutomations
        if let rail = automationsRowRail {
            bindAppearanceReactiveLayer(rail) { [weak self] view in view.layer?.backgroundColor = self?.sidebarSelectionRailColor().cgColor }
        }
    }

    func makeResourcesSidebarRow() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setAccessibilityIdentifier("sidebar-resources")

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "gauge.with.dots.needle.50percent", accessibilityDescription: "Resources")?.withSymbolConfiguration(
            .init(pointSize: 11, weight: .medium))
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: "Resources")
        titleLabel.font = Typography.controlLabel
        titleLabel.textColor = .labelColor

        let header = NSStackView(views: [icon, titleLabel, NSView(), makeSidebarBadgeTrailingSlot()])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        header.wantsLayer = true
        header.layer?.cornerRadius = UIRadius.regular
        header.translatesAutoresizingMaskIntoConstraints = false
        resourcesHeaderStack = header
        header.addGestureRecognizer(NSClickGestureRecognizer(target: host, action: #selector(AppKitController.resourcesRowClicked)))

        container.addSubview(header)
        let rail = NSView()
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.wantsLayer = true
        rail.isHidden = true
        container.addSubview(rail)
        resourcesRowRail = rail
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor), header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor), header.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            rail.leadingAnchor.constraint(equalTo: container.leadingAnchor), rail.widthAnchor.constraint(equalToConstant: 2),
            rail.topAnchor.constraint(equalTo: header.topAnchor), rail.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])
        updateResourcesRowAppearance()
        return container
    }

    func updateResourcesRowAppearance() {
        guard let header = resourcesHeaderStack else { return }
        header.layer?.borderWidth = 0
        header.layer?.backgroundColor = NSColor.clear.cgColor
        resourcesRowRail?.isHidden = !host.showingResources
        if let rail = resourcesRowRail {
            bindAppearanceReactiveLayer(rail) { [weak self] view in view.layer?.backgroundColor = self?.sidebarSelectionRailColor().cgColor }
        }
    }

    func makePortsSidebarRow() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setAccessibilityIdentifier("sidebar-ports")

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: "Ports")?.withSymbolConfiguration(
            .init(pointSize: 11, weight: .medium))
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: "Ports")
        titleLabel.font = Typography.controlLabel
        titleLabel.textColor = .labelColor

        let header = NSStackView(views: [icon, titleLabel, NSView(), makeSidebarBadgeTrailingSlot()])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        header.wantsLayer = true
        header.layer?.cornerRadius = UIRadius.regular
        header.translatesAutoresizingMaskIntoConstraints = false
        portsHeaderStack = header
        header.addGestureRecognizer(NSClickGestureRecognizer(target: host, action: #selector(AppKitController.portsRowClicked)))

        container.addSubview(header)
        let rail = NSView()
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.wantsLayer = true
        rail.isHidden = true
        container.addSubview(rail)
        portsRowRail = rail
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor), header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor), header.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            rail.leadingAnchor.constraint(equalTo: container.leadingAnchor), rail.widthAnchor.constraint(equalToConstant: 2),
            rail.topAnchor.constraint(equalTo: header.topAnchor), rail.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])
        updatePortsRowAppearance()
        return container
    }

    func updatePortsRowAppearance() {
        guard let header = portsHeaderStack else { return }
        header.layer?.borderWidth = 0
        header.layer?.backgroundColor = NSColor.clear.cgColor
        portsRowRail?.isHidden = !host.showingPorts
        if let rail = portsRowRail {
            bindAppearanceReactiveLayer(rail) { [weak self] view in view.layer?.backgroundColor = self?.sidebarSelectionRailColor().cgColor }
        }
    }

    func makeUsageSidebarRow() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setAccessibilityIdentifier("sidebar-usage")

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "chart.bar", accessibilityDescription: "Usage")?.withSymbolConfiguration(
            .init(pointSize: 11, weight: .medium))
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: "Usage")
        titleLabel.font = Typography.controlLabel
        titleLabel.textColor = .labelColor

        let header = NSStackView(views: [icon, titleLabel, NSView(), makeSidebarBadgeTrailingSlot()])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        header.wantsLayer = true
        header.layer?.cornerRadius = UIRadius.regular
        header.translatesAutoresizingMaskIntoConstraints = false
        usageHeaderStack = header
        header.addGestureRecognizer(NSClickGestureRecognizer(target: host, action: #selector(AppKitController.usageRowClicked)))

        container.addSubview(header)
        let rail = NSView()
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.wantsLayer = true
        rail.isHidden = true
        container.addSubview(rail)
        usageRowRail = rail
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor), header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor), header.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            rail.leadingAnchor.constraint(equalTo: container.leadingAnchor), rail.widthAnchor.constraint(equalToConstant: 2),
            rail.topAnchor.constraint(equalTo: header.topAnchor), rail.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])
        updateUsageRowAppearance()
        return container
    }

    func updateUsageRowAppearance() {
        guard let header = usageHeaderStack else { return }
        header.layer?.borderWidth = 0
        header.layer?.backgroundColor = NSColor.clear.cgColor
        usageRowRail?.isHidden = !host.showingUsage
        if let rail = usageRowRail {
            bindAppearanceReactiveLayer(rail) { [weak self] view in view.layer?.backgroundColor = self?.sidebarSelectionRailColor().cgColor }
        }
    }

    func makePromptsSidebarRow() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setAccessibilityIdentifier("sidebar-prompts")

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: "Prompts")?.withSymbolConfiguration(
            .init(pointSize: 11, weight: .medium))
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: "Prompts")
        titleLabel.font = Typography.controlLabel
        titleLabel.textColor = .labelColor

        // A muted count: unlike the Alerts badge it asks for nothing, so it stays out of the attention colors.
        let badge = NSTextField(labelWithString: "")
        badge.font = Typography.monoBadge
        badge.textColor = .secondaryLabelColor
        badge.alignment = .right
        badge.isHidden = true
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        promptsRowBadge = badge

        let header = NSStackView(views: [icon, titleLabel, NSView(), badge, makeSidebarBadgeTrailingSlot()])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        header.wantsLayer = true
        header.layer?.cornerRadius = UIRadius.regular
        header.translatesAutoresizingMaskIntoConstraints = false
        promptsHeaderStack = header
        header.addGestureRecognizer(NSClickGestureRecognizer(target: host, action: #selector(AppKitController.promptsRowClicked)))

        container.addSubview(header)
        let rail = NSView()
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.wantsLayer = true
        rail.isHidden = true
        container.addSubview(rail)
        promptsRowRail = rail
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor), header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor), header.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            rail.leadingAnchor.constraint(equalTo: container.leadingAnchor), rail.widthAnchor.constraint(equalToConstant: 2),
            rail.topAnchor.constraint(equalTo: header.topAnchor), rail.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])
        updatePromptsRowAppearance()
        return container
    }

    /// Shows the number of saved prompts across reachable devices, hidden at zero.
    func updatePromptsSidebarRow(count: Int) {
        promptsRowBadge?.stringValue = "\(count)"
        promptsRowBadge?.isHidden = count == 0
    }

    func updatePromptsRowAppearance() {
        guard let header = promptsHeaderStack else { return }
        header.layer?.borderWidth = 0
        header.layer?.backgroundColor = NSColor.clear.cgColor
        promptsRowRail?.isHidden = !host.showingPrompts
        if let rail = promptsRowRail {
            bindAppearanceReactiveLayer(rail) { [weak self] view in view.layer?.backgroundColor = self?.sidebarSelectionRailColor().cgColor }
        }
    }

    func makeSessionsSidebarRow() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setAccessibilityIdentifier("sidebar-sessions")

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "Sessions")?.withSymbolConfiguration(
            .init(pointSize: 11, weight: .medium))
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: "Sessions")
        titleLabel.font = Typography.controlLabel
        titleLabel.textColor = .labelColor

        let header = NSStackView(views: [icon, titleLabel, NSView(), makeSidebarBadgeTrailingSlot()])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        header.wantsLayer = true
        header.layer?.cornerRadius = UIRadius.regular
        header.translatesAutoresizingMaskIntoConstraints = false
        sessionsHeaderStack = header
        header.addGestureRecognizer(NSClickGestureRecognizer(target: host, action: #selector(AppKitController.sessionsRowClicked)))

        container.addSubview(header)
        let rail = NSView()
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.wantsLayer = true
        rail.isHidden = true
        container.addSubview(rail)
        sessionsRowRail = rail
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: container.topAnchor), header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: container.trailingAnchor), header.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            rail.leadingAnchor.constraint(equalTo: container.leadingAnchor), rail.widthAnchor.constraint(equalToConstant: 2),
            rail.topAnchor.constraint(equalTo: header.topAnchor), rail.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])
        updateSessionsRowAppearance()
        return container
    }

    func updateSessionsRowAppearance() {
        guard let header = sessionsHeaderStack else { return }
        header.layer?.borderWidth = 0
        header.layer?.backgroundColor = NSColor.clear.cgColor
        sessionsRowRail?.isHidden = !host.showingSessions
        if let rail = sessionsRowRail {
            bindAppearanceReactiveLayer(rail) { [weak self] view in view.layer?.backgroundColor = self?.sidebarSelectionRailColor().cgColor }
        }
    }

    func makeSidebarTopBarRow() -> NSView {
        let row = NSView()

        let iconView = NSImageView()
        if let appIcon = NSApp.applicationIconImage.copy() as? NSImage {
            appIcon.size = NSSize(width: 18, height: 18)
            iconView.image = appIcon
        } else {
            iconView.image = NSImage(systemSymbolName: "square.grid.2x2.fill", accessibilityDescription: "Spaces")
            iconView.contentTintColor = sidebarRunningIndicatorColor()
        }
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([iconView.widthAnchor.constraint(equalToConstant: 18), iconView.heightAnchor.constraint(equalToConstant: 18)])

        // The window titlebar is hidden, so the app name lives here next to the logo.
        let appNameLabel = NSTextField(labelWithString: "Spaces")
        appNameLabel.font = Typography.sectionTitle
        appNameLabel.textColor = .labelColor
        appNameLabel.setContentHuggingPriority(.required, for: .horizontal)

        // Replaces the hidden titlebar's subtitle as the passive desktop-control
        // signal: visible only while another Spaces instance owns global shortcuts.
        let statusIcon = NSImageView()
        statusIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Desktop control unavailable")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
        statusIcon.contentTintColor = .systemOrange
        statusIcon.isHidden = true
        statusIcon.setContentHuggingPriority(.required, for: .horizontal)
        desktopControlStatusIcon = statusIcon

        let mobileButton = host.sidebarRowIconButton(
            symbol: "desktopcomputer.and.macbook", tooltip: "Devices", action: #selector(DevicePairingController.showMobileConnection))
        mobileButton.target = host.devicePairing
        mobileButton.setAccessibilityIdentifier("sidebar-device-pairing")
        let settingsButton = host.sidebarRowIconButton(
            symbol: "gearshape", tooltip: "User settings", action: #selector(AppKitController.showSettings))
        let reloadButton = host.sidebarRowIconButton(symbol: "arrow.clockwise", tooltip: "Reload", action: #selector(AppKitController.reloadTapped))

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(iconView)
        stack.addArrangedSubview(appNameLabel)
        stack.addArrangedSubview(NSView())
        stack.addArrangedSubview(statusIcon)
        stack.addArrangedSubview(mobileButton)
        stack.addArrangedSubview(settingsButton)
        stack.addArrangedSubview(reloadButton)

        row.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: row.leadingAnchor), stack.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            stack.topAnchor.constraint(equalTo: row.topAnchor), stack.bottomAnchor.constraint(equalTo: row.bottomAnchor),
        ])
        return row
    }

    func makeAlertsSidebarRow() -> NSView {
        let row = NSView()
        row.setAccessibilityIdentifier("sidebar-alerts")

        let bellIcon = NSImageView()
        bellIcon.image = NSImage(systemSymbolName: "bell", accessibilityDescription: "Alerts")?.withSymbolConfiguration(
            .init(pointSize: 11, weight: .medium))
        bellIcon.contentTintColor = .secondaryLabelColor
        bellIcon.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: "Alerts")
        titleLabel.font = Typography.controlLabel
        titleLabel.textColor = .labelColor

        let hintLabel = NSTextField(labelWithString: host.shortcuts.footerShortcutHint(for: .guiAlertsShortcut))
        hintLabel.font = Typography.caption
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.setContentHuggingPriority(.required, for: .horizontal)

        let badge = NSTextField(labelWithString: "")
        badge.font = Typography.monoBadgeStrong
        badge.textColor = sidebarFailedIndicatorColor()
        badge.alignment = .right
        badge.isBordered = false
        badge.isEditable = false
        badge.drawsBackground = false
        badge.isHidden = true
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        alertsRowBadge = badge

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 8, bottom: 7, right: 8)
        stack.wantsLayer = true
        stack.layer?.cornerRadius = UIRadius.regular
        stack.layer?.borderWidth = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(bellIcon)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(hintLabel)
        stack.addArrangedSubview(NSView())  // spacer
        stack.addArrangedSubview(badge)
        stack.addArrangedSubview(makeSidebarBadgeTrailingSlot())
        alertsRowStack = stack

        row.addSubview(stack)
        // Selection rail: a squared teal bar shown while the Alerts view is active. It sits on the row's own
        // leading edge (just left of the bell), not the window edge — a single short row's rail is lost in the
        // top-left corner, so it is inset here rather than aligned to the outline's window-edge workspace rail.
        let rail = NSView()
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.wantsLayer = true
        rail.isHidden = true
        row.addSubview(rail)
        alertsRowRail = rail

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: row.leadingAnchor), stack.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            stack.topAnchor.constraint(equalTo: row.topAnchor), stack.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            rail.leadingAnchor.constraint(equalTo: row.leadingAnchor), rail.widthAnchor.constraint(equalToConstant: 2),
            rail.topAnchor.constraint(equalTo: row.topAnchor), rail.bottomAnchor.constraint(equalTo: row.bottomAnchor),
        ])

        let click = NSClickGestureRecognizer(target: host, action: #selector(AppKitController.alertsRowClicked))
        row.addGestureRecognizer(click)
        alertsRowView = row
        return row
    }

    /// Keeps top-level navigation counts in one trailing column, inset from the row edge where
    /// project and workspace rows carry their accessories.
    private func makeSidebarBadgeTrailingSlot() -> NSView {
        let slot = NSView()
        slot.translatesAutoresizingMaskIntoConstraints = false
        slot.setContentHuggingPriority(.required, for: .horizontal)
        slot.setContentCompressionResistancePriority(.required, for: .horizontal)
        slot.widthAnchor.constraint(equalToConstant: 16).isActive = true
        return slot
    }

    func updateAlertsRowAppearance() {
        guard let stack = alertsRowStack else { return }
        let isShowingAlerts = host.showingAlerts
        // Selection reads from the leading teal rail alone (matching the workspace selection) — no fill/border.
        stack.layer?.borderWidth = 0
        stack.layer?.backgroundColor = NSColor.clear.cgColor
        alertsRowRail?.isHidden = !isShowingAlerts
        if let rail = alertsRowRail {
            bindAppearanceReactiveLayer(rail) { [weak self] view in view.layer?.backgroundColor = self?.sidebarSelectionRailColor().cgColor }
        }
    }

    /// The cycling row, pinned at the bottom of the sidebar above the app identity footer: which set
    /// the next/previous window shortcuts rotate over, how many windows that set holds, and the
    /// shortcut that steps the mode.
    ///
    /// It reports state and opens a menu, so unlike Alerts and Automations it is not a selection
    /// destination: no selected fill, no selection rail, no keyboard focus, and no place in the
    /// sidebar's arrow navigation, which walks the outline alone.
    func makeCycleModeRow() -> NSView {
        // `PressableView` (not a plain `NSView`) so `AXPress` actually opens the mode menu: the row is
        // announced as an accessibility button below, but its only interaction is the click gesture
        // recognizer added at the bottom of this function, which `AXPress` does not trigger on its own.
        let row = PressableView()
        row.setAccessibilityIdentifier("sidebar-cycle-mode")
        // A button in the accessibility tree, because that is what it does: one press opens the mode
        // menu. The E2E reads the mode and the count off the label this row publishes.
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.button)
        row.onAccessibilityPress = { [weak self] in self?.showCycleModeMenu() }

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "Cycling")?.withSymbolConfiguration(
            .init(pointSize: 11, weight: .medium))
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        cycleModeRowIcon = icon

        let titleLabel = NSTextField(labelWithString: "Cycling")
        titleLabel.font = Typography.caption
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let modeLabel = NSTextField(labelWithString: "")
        modeLabel.font = Typography.metadataTitle
        modeLabel.textColor = Theme.accent
        modeLabel.maximumNumberOfLines = 1
        modeLabel.lineBreakMode = .byTruncatingTail
        // Above the hint's own compression resistance (set below) so the hint detaches before the
        // mode name truncates, per docs/design.md. Still below the count's `.required`: if the row
        // is squeezed past the point where detaching the hint is enough, the mode name gives way
        // before the count does, since the number is the row's whole point and a truncated mode name
        // still reads.
        modeLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        cycleModeRowModeLabel = modeLabel

        let countLabel = NSTextField(labelWithString: "")
        countLabel.font = Typography.monoCaption
        countLabel.textColor = .secondaryLabelColor
        countLabel.maximumNumberOfLines = 1
        countLabel.lineBreakMode = .byTruncatingTail
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        cycleModeRowCountLabel = countLabel

        let hintLabel = NSTextField(labelWithString: host.shortcuts.footerShortcutHint(for: .guiCycleModeShortcut))
        hintLabel.font = Typography.caption
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.maximumNumberOfLines = 1
        hintLabel.setContentHuggingPriority(.required, for: .horizontal)
        // Below the mode and count labels' compression resistance (set above), matching the
        // `.detachOnlyIfNecessary` visibility priority given to this view on the stack below: a
        // narrow sidebar keeps the state text and drops the shortcut reminder first, not the other
        // way around.
        hintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cycleModeRowHintLabel = hintLabel

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(modeLabel)
        stack.addArrangedSubview(countLabel)
        stack.addArrangedSubview(NSView())  // spacer
        stack.addArrangedSubview(hintLabel)
        // The count slot can grow to a phrase ("no alerts"), and a narrow sidebar has to keep
        // the state rather than the reminder of how to change it, so the hint is what leaves.
        stack.setVisibilityPriority(.detachOnlyIfNecessary, for: hintLabel)

        row.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: row.leadingAnchor), stack.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            stack.topAnchor.constraint(equalTo: row.topAnchor), stack.bottomAnchor.constraint(equalTo: row.bottomAnchor),
        ])

        row.addGestureRecognizer(NSClickGestureRecognizer(target: host, action: #selector(AppKitController.cycleModeRowClicked)))
        cycleModeRowView = row
        refreshCycleModeRow()
        return row
    }

    /// Repaints the cycling row from the mode in effect and the size of its set. Called wherever that
    /// set, the workspace Workspace mode resolves, or the hint's chord can have moved: every sidebar
    /// data apply, every panel layout change (a pane opening or closing), every mode change, every
    /// workspace-selection change (`refreshSidebarSelectionRows`), every shortcut-specs reload
    /// (`ShortcutsController.loadShortcutSpecs`), and every cycle press (`WindowFocusController.cycleWindows`).
    ///
    /// Every one of those triggers funnels through here, so this is also the single place that starts
    /// the throttled Chrome refresh behind the Workspace and Open sessions counts: see
    /// `WindowFocusController.refreshCycleModeBrowserState` for the once-per-couple-of-seconds cap that
    /// keeps a busy trigger (a live workspace applies several times a second) from putting Chrome
    /// scripting in a loop.
    @discardableResult func refreshCycleModeRow() -> CycleModeRowModel {
        let model = host.windowFocus.cycleModeRowModel()
        cycleModeRowModeLabel?.stringValue = model.mode.displayName
        cycleModeRowCountLabel?.stringValue = model.countText
        cycleModeRowView?.setAccessibilityLabel(model.accessibilityLabel)
        // The hint names the chord that steps the mode, which can change out from under the row: a
        // rebind or a leader change reloads `host.shortcuts`' specs without rebuilding the row, so the
        // hint is repainted here rather than only once at row build time.
        cycleModeRowHintLabel?.stringValue = host.shortcuts.footerShortcutHint(for: .guiCycleModeShortcut)
        // An empty set is a state worth reading at a glance: the glyph goes muted so the row says
        // "nothing to cycle" without a second label.
        cycleModeRowIcon?.contentTintColor = model.isEmpty ? .tertiaryLabelColor : Theme.accent
        host.windowFocus.refreshCycleModeBrowserState()
        return model
    }

    /// The cycling row's menu: the four modes in the order the mode shortcut steps through them, the
    /// one in effect checked. Picking one runs the same selection the shortcut does.
    func showCycleModeMenu() {
        guard let row = cycleModeRowView else { return }
        let menu = NSMenu()
        let currentMode = host.windowFocus.windowCycleMode
        for mode in WindowCycleMode.allCases {
            let item = NSMenuItem(title: mode.displayName, action: #selector(AppKitController.selectCycleModeFromMenu(_:)), keyEquivalent: "")
            item.target = host
            item.representedObject = mode.rawValue
            item.toolTip = CycleModeRowModel.menuItemDescription(for: mode)
            item.state = mode == currentMode ? .on : .off
            menu.addItem(item)
        }
        // The row is pinned to the sidebar footer, so a menu that grows downward from its top edge
        // (the showWorkspaceOverflowMenu pattern) would spill past the window's bottom edge.
        // Anchoring the last item at the row's top-left corner instead makes the menu grow upward
        // from there, keeping it above the row and inside the window.
        menu.popUp(positioning: menu.items.last, at: NSPoint(x: row.bounds.minX, y: row.bounds.maxY), in: row)
    }
}
