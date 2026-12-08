import SwiftUI
import spacesdevicecore

/// Classifies an incoming `spaces://` URL for `onOpenURL`. Both link kinds share the `spaces`
/// scheme, so routing must key off shape (scheme+host), not parse success: a pairing-shaped URL
/// always routes to `.pairing`, even when malformed, so `preparePairingLink` — which owns parsing
/// and surfaces failures via `errorMessage` — gets the chance to report the error. Routing on
/// `SpacesDevicePairingLink.parse` success instead would let a thrown parse error be swallowed by
/// `try?` and silently fall through to the terminal-link branch (or "unrecognized"), leaving the
/// user with no feedback. A pure function so the shape-vs-parse decision is unit-testable without
/// a live View.
enum SpacesIncomingLinkRoute: Equatable {
    case pairing(URL)
    case terminal(SpacesTerminalDeepLink)
    case unrecognized(URL)

    static func route(for url: URL) -> SpacesIncomingLinkRoute {
        if url.scheme == SpacesDevicePairingLink.scheme, url.host == SpacesDevicePairingLink.host { return .pairing(url) }
        if let link = SpacesTerminalDeepLink.parse(url) { return .terminal(link) }
        return .unrecognized(url)
    }
}

/// The app shell: a native bottom tab bar with one NavigationStack per tab. Tab selection
/// lives on the model so pairing links, auth recovery, and the not-paired state can switch
/// tabs programmatically.
struct RootTabView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var model: SpacesMobileAppModel

    var body: some View {
        // The banner is stacked above the TabView rather than applied as a top safeAreaInset:
        // the UIKit navigation bars inside each tab position their toolbar items against the
        // scene's safe area, not SwiftUI's extra inset, so an inset banner would sit on top of
        // nav-bar buttons (e.g. the Alerts "Clear" button under "Turn Off").
        VStack(spacing: 0) {
            demoModeBanner
            TabView(selection: $model.selectedTab) {
                // No `.id(model.activeDeviceID)` on Alerts/Agents: both list every paired device's own
                // content regardless of which one is selected, so a device switch must not tear their
                // navigation stacks down the way it does for the selected-device-only tabs below.
                AlertsTabView(model: model).tag(SpacesMobileTab.alerts).tabItem { Label("Alerts", systemImage: "bell") }.badge(
                    model.undismissedAlertCount)
                SpacesTabView(model: model).id(model.activeDeviceID).tag(SpacesMobileTab.spaces).tabItem {
                    Label("Spaces", systemImage: "rectangle.stack")
                }
                AgentsTabView(model: model).tag(SpacesMobileTab.agents).tabItem { Label("Agents", systemImage: "cpu") }
                AutomationsTabView(model: model).tag(SpacesMobileTab.automations).tabItem {
                    Label("Automations", systemImage: "clock.arrow.circlepath")
                }.badge(model.automationRunningRunCount)
                SettingsTabView(model: model).tag(SpacesMobileTab.settings).tabItem { Label("Settings", systemImage: "gearshape") }
            }
        }.overlay(alignment: .top) {
            if let event = model.alertBanner {
                AlertBannerView(event: event, onOpen: { model.openAlertBanner() }, onDismiss: { model.dismissAlertBanner() })
            }
        }.animation(.easeOut(duration: 0.2), value: model.alertBanner?.id).onChange(of: model.undismissedAlertCount, initial: true) {
            Task { await model.syncApplicationBadge() }
        }.tint(Theme.accent).alert("Connection Error", isPresented: errorAlertBinding) {
            Button("OK", role: .cancel) { model.dismissError() }
        } message: {
            Text(model.errorMessage ?? "")
        }.alert("Deleted Workspace", isPresented: deletedWorkspaceNoticeBinding) {
            Button("OK", role: .cancel) { model.dismissDeletedWorkspaceNotice() }
        } message: {
            Text(model.deletedWorkspaceNotice ?? "")
        }.alert("Started Workspace", isPresented: startedWorkspaceNoticeBinding) {
            Button("OK", role: .cancel) { model.dismissStartedWorkspaceNotice() }
        } message: {
            Text(model.startedWorkspaceNotice ?? "")
        }
        // Applying a staged build to a blocked device is the one thing this app does on its own, so its
        // one report lives at the shell: it is about the device, not about whichever tab happens to be
        // on screen when the wait runs out.
        .alert(stagedApplyAlertTitle, isPresented: stagedApplyDidNotLandBinding, presenting: model.stagedApplyDidNotLandAlert) { _ in
            Button("Try Again") { Task { await model.retryStagedApply() } }
            Button("Not Now", role: .cancel) { model.dismissStagedApplyDidNotLandAlert() }
        } message: { alert in
            Text(alert.message)
        }
        // The restore offer is about the device, not about whichever tab is on screen, so it lives at the
        // shell like the staged-apply report above. Presented on the offer itself: the model raises one
        // when a device starts reporting a record it has not answered (which is also what a return to the
        // foreground refreshes into), and retires it once the record is answered, which is what closes
        // this sheet.
        .sheet(item: $model.sessionRestoreOffer) { offer in SessionRestoreOfferSheet(model: model, offer: offer) }
        // Reported after the sheet closes rather than inside it: the answer landed, and these are the
        // agents the device could not bring back with the rest.
        .alert("Some sessions could not be restored", isPresented: sessionRestoreFailureBinding, presenting: model.sessionRestoreFailureReport) { _ in
            Button("OK", role: .cancel) { model.dismissSessionRestoreFailureReport() }
        } message: { report in
            Text(report)
        }.onChange(of: model.isShowingConnectionSettings) { _, isShowing in if isShowing { model.selectedTab = .settings } }.onOpenURL { url in
            switch SpacesIncomingLinkRoute.route(for: url) {
            case .pairing(let url): model.preparePairingLink(url)
            case .terminal(let link): Task { await model.openTerminalDeepLink(link) }
            case .unrecognized(let url): NSLog("Ignoring unrecognized spaces link: %@", url.absoluteString)
            }
        }
        // The browser proxy serves the whole app, so its lifetime follows the app shell rather than the
        // Spaces tab: backgrounding closes its tunnels, and foregrounding restores them. Backgrounding
        // also ends any run of failed refreshes, since a suspended app has no stream open and cannot claim
        // the connection kept failing while it was away.
        .task {
            // A shell that mounts with the scene already backgrounded gets no `.background` change to arm
            // the endpoint gate from: see `noteInitialSceneIsBackgrounded`.
            model.noteInitialSceneIsBackgrounded(scenePhase == .background)
            model.browserProxyStart()
            // A normal cold launch mounts already `.active` and gets no `.active` change of its own to
            // start streams from below; a launch that restores into the background is left to the
            // `.active` change whenever it actually comes to the foreground.
            if scenePhase != .background {
                model.startDeviceStreams()
                // The initial load and its loading state: nothing else calls `refresh()` on a cold
                // launch (device switch, pairing, and Demo Mode toggle already call it explicitly from
                // Settings, and foreground resume goes through `resumeFromBackground()`), so without
                // this, `overview` stays nil and `isLoading` stays false until the first stream frame
                // lands, and a screen like `SpacesTabView` reads that as the empty state rather than
                // loading for as long as the connect takes.
                if model.settings.isPaired { await model.refresh() }
            }
        }.onDisappear {
            // A StoreKit entitlement change can swap this shell out for the paywall while the scene
            // stays `.active`, so no scene-phase change reaches `.background` to stop these (and end the
            // failure-streak run alongside them) on its own. Idempotent alongside that branch:
            // `stopDeviceStreams()` cancelling an already-disabled coordinator, clearing an already-nil
            // relative-time task, and ending an already-ended streak are all no-ops, so disappearing and
            // then actually backgrounding costs nothing extra.
            model.stopDeviceStreams()
        }.onChange(of: scenePhase) { _, newPhase in
            DevicePerformanceLog.sceneChanged(phase: scenePhaseName(newPhase), openTerminal: model.activeTerminalSessionID != nil)
            switch newPhase {
            case .active:
                model.browserProxyStart()
                // Returning to the foreground is the moment this device has plausibly moved networks
                // (e.g. walked back home onto the LAN after being away on the tailnet). Clearing every
                // paired device's cached active host means the next connect re-evaluates `hosts` from
                // the top, preferring the LAN address again when it is reachable rather than staying on
                // the slower tailnet path out of habit. That alone only resets the persisted store, so
                // also reset every live client: each one keeps its own in-memory resolver cache and open
                // connection independent of the store until something makes it fail over on its own (see
                // `SpacesDeviceEndpointResolver`). The command path's live client is reset inside
                // `resumeFromBackground()` below; every paired device's overview-stream resolver is reset
                // right here, synchronously and before `startDeviceStreams()` reopens the streams
                // (`resetDeviceStreamEndpointsForForeground()`), so a stream cannot reconnect straight to
                // its previously proven winner ahead of this reset the way an unordered `Task` could.
                // Both resets deliberately leave any open terminal viewer's own stream alone.
                SpacesMobileDeviceStore.clearActiveHosts()
                model.resetDeviceStreamEndpointsForForeground()
                model.resumeTerminalWatch()
                // Every paired device's overview stream is foreground-only; opened here rather than
                // awaited alongside the read below, since a stream reconnecting is not itself something a
                // screen needs to wait on the way `resumeFromBackground()`'s endpoint reset is.
                model.startDeviceStreams()
                // The endpoint reset and the one read of the device the shell does on this transition,
                // in that order and in a single task: see `resumeFromBackground`. The read is here at the
                // shell rather than left to the stream's own reconnect, since it also proves the foreground
                // endpoint re-preference actually reached a live connection before other screens' redials
                // are released (`waitForForegroundEndpointRefresh`).
                Task { await model.resumeFromBackground() }
            case .background:
                model.browserProxyStop()
                // A forward's listener cannot serve while the app is suspended, so ports stay open only
                // while the app is in the foreground.
                model.portForwarding.manager.stopAll()
                // Closes the gate an open terminal's foreground redial waits behind, so the redial cannot
                // run ahead of the endpoint reset the `.active` branch above performs.
                model.noteBackgroundedForEndpointRefresh()
                // An open terminal detail survives backgrounding, so watching has to be ended here or the
                // app would go on treating a session the user cannot see as the one they are looking at
                // and swallow the bells it rings while away.
                model.suspendTerminalWatch()
                // Also ends the connection's failure-streak run (`stopDeviceStreams()` calls
                // `noteConnectionMonitoringPaused()` itself): nothing above this reads the streak or its
                // generation, so ending it here instead of first changes nothing about the other two calls.
                model.stopDeviceStreams()
            case .inactive: break
            @unknown default: break
            }
        }
    }

    /// `ScenePhase` has no `String` conversion of its own; this is the on-device performance log's
    /// `app_scene_phase` vocabulary (`active`/`inactive`/`background`), matched to the three cases the
    /// switch above actually branches on. An unrecognized future case reports `inactive`, the phase this
    /// app already treats as a no-op transitional state.
    private func scenePhaseName(_ phase: ScenePhase) -> String {
        switch phase {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "inactive"
        }
    }

    private var errorAlertBinding: Binding<Bool> { Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.dismissError() } }) }

    /// The alert's title has to be readable when the alert is absent (SwiftUI evaluates it either way),
    /// so it collapses to empty rather than forcing the state to survive the dismissal that clears it.
    private var stagedApplyAlertTitle: String { model.stagedApplyDidNotLandAlert?.title ?? "" }

    private var stagedApplyDidNotLandBinding: Binding<Bool> {
        Binding(get: { model.stagedApplyDidNotLandAlert != nil }, set: { if !$0 { model.dismissStagedApplyDidNotLandAlert() } })
    }

    private var sessionRestoreFailureBinding: Binding<Bool> {
        Binding(get: { model.sessionRestoreFailureReport != nil }, set: { if !$0 { model.dismissSessionRestoreFailureReport() } })
    }

    private var startedWorkspaceNoticeBinding: Binding<Bool> {
        Binding(get: { model.startedWorkspaceNotice != nil }, set: { if !$0 { model.dismissStartedWorkspaceNotice() } })
    }

    private var deletedWorkspaceNoticeBinding: Binding<Bool> {
        Binding(get: { model.deletedWorkspaceNotice != nil }, set: { if !$0 { model.dismissDeletedWorkspaceNotice() } })
    }

    /// Slim accent-tinted strip pinned above every tab while Demo Mode is on, so the sample-data context
    /// stays visible on all four tabs and one tap turns it off. Absent (zero height) when Demo Mode is off.
    @ViewBuilder private var demoModeBanner: some View {
        if model.isDemoModeEnabled {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.stars").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
                Text("Demo Mode — sample data").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
                Button("Turn Off") {
                    model.setDemoMode(false)
                    Task { await model.refresh() }
                }.font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent).buttonStyle(.plain)
            }.padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity)
                // accentTint is translucent, so back it with the app background; both extend under
                // the status bar because the banner is the topmost view while Demo Mode is on.
                .background { Theme.accentTint.ignoresSafeArea(edges: .top) }.background { Theme.bg.ignoresSafeArea(edges: .top) }.overlay(
                    Rectangle().frame(height: 1).foregroundStyle(Theme.border), alignment: .bottom
                ).accessibilityIdentifier("demo.banner")
        }
    }
}
