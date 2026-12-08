import SwiftUI
import spacesdevicecore

/// Agents tab: every coding-agent row across every paired device's workspaces, grouped by activity. A
/// device with no cached overview yet (not streamed since launch, or unpaired) contributes no rows; an
/// offline device (streamed once, then dropped) keeps its last-known rows, dimmed.
struct AgentsTabView: View {
    @Bindable var model: SpacesMobileAppModel
    @State private var selectedSession: SelectedTerminalSessionRoute?
    @State private var showsSessionSearch = false
    @State private var usageEntries: [AgentUsageEntry] = []
    private static let usageRefreshSeconds = 60.0

    var body: some View {
        NavigationStack {
            // An agent row is a live session the user already started, so this tab opens sessions and
            // never shows the launch screen: the shared navigation's pending-launch route stays permanently
            // empty. Resuming a not-running pin awaits the daemon here instead and opens its session.
            content.task { await refreshUsageWhileVisible() }.background(Theme.bg.ignoresSafeArea()).navigationTitle("Agents").tint(Theme.accent)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showsSessionSearch = true
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }.accessibilityLabel("Search Sessions").accessibilityIdentifier("agents.searchSessions")
                    }
                }.terminalSessionNavigation(model: model, selectedSession: $selectedSession, pendingTerminalLaunch: .constant(nil)).sheet(
                    isPresented: $showsSessionSearch
                ) { SessionSearchSheet(appModel: model, onResumed: { selectedSession = $0 }) }
        }.accessibilityIdentifier("tab.agents")
    }

    @ViewBuilder private var content: some View {
        if model.agentGroups.isEmpty && usageEntries.isEmpty {
            ContentUnavailableView {
                Label("No Active Agents", systemImage: "cpu")
            } description: {
                Text("Blocked, finished, and working coding agents show up here. Start one by running its command in a workspace terminal.")
            }
        } else {
            List {
                AgentUsageBand(entries: usageEntries)
                ForEach(model.agentGroups) { group in agentGroupSection(group) }
            }.listStyle(.plain).scrollContentBackground(.hidden)
        }
    }

    /// Reads the limits when the tab appears and again every `usageRefreshSeconds` while it stays on screen.
    /// SwiftUI cancels the task when the tab goes away.
    private func refreshUsageWhileVisible() async {
        while !Task.isCancelled {
            usageEntries = await model.readAgentUsageEntries()
            try? await Task.sleep(for: .seconds(Self.usageRefreshSeconds))
        }
    }

    @ViewBuilder private func agentGroupSection(_ group: SpacesMobileAgentGroup) -> some View {
        HeaderBand {
            Text(group.kind.label).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
            Spacer(minLength: 0)
            Text("\(group.entries.count)").font(.system(size: 12)).foregroundStyle(Theme.mutedSecondary).monospacedDigit()
        }.accessibilityIdentifier("agents.band.\(group.kind.rawValue)").bandListHeaderRow()
        ForEach(group.entries) { entry in agentRow(entry).bandListRow() }
    }

    @ViewBuilder private func agentRow(_ entry: SpacesMobileAgentEntry) -> some View {
        let row = entry.runtimeRow
        // Agent dots never read dismissal (see `statusDotKind(exitAcknowledged:)`), so this row's own
        // acknowledgment state is inert; passing `false` says so rather than reaching into the model for
        // an answer this row family never uses.
        let button = Button {
            activateAgentRow(entry)
        } label: {
            BandRow(dotKind: row.statusDotKind(exitAcknowledged: false), tile: .tile(for: .codingAgents), title: row.title, detail: entry.detail) {
                if row.pinID != nil { RowPinGlyph() }
                if row.brief != nil { RowBriefGlyph() }
                if row.sessionID != nil { RowChevron() } else if row.canRun { RowPlayIndicator() }
            }
        }.buttonStyle(.plain).disabled(isAgentRowDisabled(entry)).opacity(entry.isDeviceOffline ? Theme.offlineRowOpacity : 1)
            .accessibilityIdentifier("agents.row.\(entry.id)")
        if model.hasDismissableAlerts(for: row, deviceID: entry.deviceID) || model.comeBackLaterTarget(for: row) != nil || model.canUnpin(row: row) {
            button.contextMenu {
                if model.comeBackLaterTarget(for: row) != nil { ComeBackLaterMenuButton(model: model, row: row, deviceID: entry.deviceID) }
                if model.hasDismissableAlerts(for: row, deviceID: entry.deviceID) {
                    DismissAlertMenuButton(model: model, row: row, deviceID: entry.deviceID)
                }
                if model.canUnpin(row: row) {
                    Button {
                        Task { await model.unpin(row: row, deviceID: entry.deviceID) }
                    } label: {
                        Label("Unpin", systemImage: "pin.slash")
                    }.disabled(model.isMutating || entry.isDeviceOffline)
                }
            }
        } else {
            button
        }
    }

    /// A row with a live session opens it. A not-running pin has none but resumes on tap, which needs its
    /// device reachable.
    private func isAgentRowDisabled(_ entry: SpacesMobileAgentEntry) -> Bool {
        let row = entry.runtimeRow
        if row.sessionID != nil { return model.isMutating }
        return !row.canRun || model.isMutating || entry.isDeviceOffline
    }

    private func activateAgentRow(_ entry: SpacesMobileAgentEntry) {
        let row = entry.runtimeRow
        if let session = model.terminalSession(for: row, in: model.overview(forDeviceID: entry.deviceID)) {
            selectedSession = SelectedTerminalSessionRoute(session: session, deviceID: entry.deviceID)
            return
        }
        guard row.canRun else { return }
        Task {
            guard let session = await model.run(row: row, deviceID: entry.deviceID) else { return }
            selectedSession = SelectedTerminalSessionRoute(session: session, deviceID: entry.deviceID)
        }
    }
}
