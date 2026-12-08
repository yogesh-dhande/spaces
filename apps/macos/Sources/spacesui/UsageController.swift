import AppKit
import Foundation
import spacesclientcore
import spacesdevicecore
import spacesterminalcore
import workspacecore

/// Owns the Usage detail pane and the weekly-limit readings it shows.
///
/// Readings exist only while the pane is open: opening it reads every connected device, then again every
/// `paneRefreshSeconds`, and a device that connects meanwhile is read as it appears. Leaving the pane
/// stops the reading and drops what was read. Each device's daemon answers from its own sources (Codex
/// live, Claude Code from its last reply), so nothing is cached beyond the latest answer per device, and a
/// device that stops answering or disconnects contributes nothing until it answers again.
@MainActor final class UsageController: NSObject {
    unowned let host: AppKitController

    init(host: AppKitController) {
        self.host = host
        super.init()
    }

    static let paneRefreshSeconds = 60.0

    private var readingsByDevice: [String: [DeviceAgentUsageReading]] = [:]
    private var connectedDeviceIDs: Set<String> = []
    private var inFlight: Set<String> = []
    private var pane: UsagePaneView?
    private var refreshTask: Task<Void, Never>?

    private var entries: [AgentUsageEntry] { AgentUsageSummary.entries(from: readingsByDevice.values.flatMap { $0 }) }

    // MARK: - Presentation

    /// Presents the pane, or when it is already showing, repaints it. Navigation cleanup runs only on
    /// entry: the host re-invokes this on every device update.
    func showUsageDetail() {
        if !host.showingUsage {
            host.projectForms.clearActiveAddFormStateAndCloseWindows()
            host.stopWorkspaceSetupDetailRefreshTimer()
            host.presentDetailPane(.usage)
            host.showingSettings = false
            let previousProjectID = host.selectedProjectID
            let previousWorkspaceID = host.selectedWorkspaceID
            host.selectedProjectID = nil
            host.selectedWorkspaceID = nil
            host.outlineView.deselectAll(nil)
            host.refreshSidebarSelectionRows(
                previousProjectID: previousProjectID, currentProjectID: nil, previousWorkspaceID: previousWorkspaceID, currentWorkspaceID: nil)
            host.updateAlertsRowAppearance()
        }
        if pane == nil {
            installPane()
            startRefreshLoop()
            refreshAll()
        }
        pane?.update(entries: entries)
    }

    /// Another pane replaced this one: the views, the readings, and the refreshing go.
    func paneDidHide() {
        guard pane != nil else { return }
        pane = nil
        refreshTask?.cancel()
        refreshTask = nil
        readingsByDevice = [:]
        connectedDeviceIDs = []
    }

    private func installPane() {
        host.clearWorkspaceDetailFooter()
        for view in host.detailContainer.subviews { view.removeFromSuperview() }
        host.detailContainer.wantsLayer = true
        bindAppearanceReactiveLayer(host.detailContainer) { [unowned host] view in
            view.layer?.backgroundColor = host.sidebar.sidebarPanelBackgroundColor().cgColor
        }
        let pane = UsagePaneView()
        pane.onOpenCodingAgentSettings = { [weak self] in self?.host.settings.openSettings(section: .codingAgents) }
        showScrollableDetailStack(pane.stack, in: host.detailContainer)
        self.pane = pane
    }

    // MARK: - Reading

    /// Reads a device the moment it connects and forgets one that disconnects, while the pane is open. The
    /// host calls this on every device state change, so it only compares sets.
    func deviceStateChanged() {
        guard pane != nil else { return }
        let connected = Set(connectedDevices().map(\.deviceID))
        let connecting = connected.subtracting(connectedDeviceIDs)
        connectedDeviceIDs = connected
        var changed = false
        for deviceID in readingsByDevice.keys where !connected.contains(deviceID) {
            readingsByDevice[deviceID] = nil
            changed = true
        }
        for deviceID in connecting { refresh(deviceID: deviceID) }
        if changed { publish() }
    }

    /// A window that is off screen stops reading, and its return with the pane still open reads once.
    func mainWindowOnScreenChanged() { if pane != nil, host.mainWindowIsOnScreen { refreshAll() } }

    private func startRefreshLoop() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.paneRefreshSeconds))
                guard !Task.isCancelled, let self else { return }
                self.refreshAll()
            }
        }
    }

    private func refreshAll() {
        guard host.mainWindowIsOnScreen else { return }
        let devices = connectedDevices()
        connectedDeviceIDs = Set(devices.map(\.deviceID))
        for device in devices { refresh(deviceID: device.deviceID) }
    }

    private struct ConnectedDevice {
        let deviceID: String
        let name: String
        let record: SpacesPairedDeviceRecord
    }

    /// Devices the app can ask: loaded, wire-compatible, with a usable credential (the local daemon included).
    private func connectedDevices() -> [ConnectedDevice] {
        host.deviceModel.deviceSections.compactMap { section in
            guard section.loadState == .loaded, host.deviceCompatibility(forDeviceID: section.deviceID)?.isCompatible != false,
                let record = host.automationDeviceRecord(deviceID: section.deviceID),
                section.isLocal || AppKitController.pairedDeviceHasRequiredCredentials(device: record)
            else { return nil }
            return ConnectedDevice(
                deviceID: section.deviceID, name: section.isLocal ? ResourcesController.localDeviceTitle : section.deviceName, record: record)
        }
    }

    private func refresh(deviceID: String) {
        // A test process has no daemon to answer, and the local device's credential recovery would start a
        // real `spacesd` that outlives the run.
        guard !SpacesTestHost.isRunningUnderXCTest(), !inFlight.contains(deviceID), host.mainWindowIsOnScreen,
            let device = connectedDevices().first(where: { $0.deviceID == deviceID })
        else { return }
        inFlight.insert(deviceID)
        let context = DeviceRequestContext(device: device.record, clientApp: SpacesDeviceClient.macOSClientApp(appVersion: AppVersion.short))
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) { Result { try SpacesDeviceClient.readAgentUsage(context: context) } }.value
            guard let self else { return }
            inFlight.remove(deviceID)
            // A device that disconnected while the request was out has no readings to keep.
            guard pane != nil, connectedDeviceIDs.contains(deviceID) else { return }
            switch result {
            case .success(let usage):
                readingsByDevice[deviceID] = usage.readings.map { DeviceAgentUsageReading(deviceID: deviceID, deviceName: device.name, reading: $0) }
            case .failure: readingsByDevice[deviceID] = nil
            }
            publish()
        }
    }

    private func publish() { pane?.update(entries: entries) }
}
