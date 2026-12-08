import AppKit
import Foundation
import Observation
import spacesclientcore
import spacesdevicecore
import spacesterminalcore
import spacesterminalghostty
import workspacecore

/// Owns this Mac's port forwards and the Ports pane that lists them beside every listening port on
/// every connected device.
///
/// A forward lasts until Stop, until its device disconnects or is unpaired, or until the app quits;
/// `AppKitController` calls `stopForwards(deviceID:)` where it already tears down per-device state.
/// The pane polls `listListeningPorts` on each connected device (this Mac's own daemon included) only
/// while it is on screen; leaving it drops the polling and the listings.
@MainActor final class PortsController: NSObject {
    unowned let host: AppKitController

    private static let pollSeconds = 5.0
    /// The viewing device's name in sentences ("4321 is in use on this Mac").
    static let thisDeviceName = "this Mac"

    private var pane: PortsPaneView?
    private var pollTask: Task<Void, Never>?
    private var observationGeneration: UInt64 = 0
    private var listings: [String: [SpacesDevicePortRow]] = [:]

    init(host: AppKitController) {
        self.host = host
        super.init()
    }

    /// The forwards open on this Mac. Created on first use so a profile that never views a remote
    /// loopback link never builds it.
    private(set) lazy var forwardManager = SpacesPortForwardManager(
        listListeningPorts: { [self] deviceID in
            guard let context = await requestContext(deviceID: deviceID) else { throw PortsError.deviceNotAvailable }
            return try await SpacesBlockingIOThread.run(name: "spaces.ports.list") { try SpacesDeviceClient.listListeningPorts(context: context) }
        },
        makeForwarder: { [self] key, localPort, onConnectionCount in
            SpacesLoopbackPortForwarder(
                localPort: localPort, remotePort: key.remotePort,
                dial: { remotePort in
                    guard let context = await self.requestContext(deviceID: key.deviceID) else { throw PortsError.deviceNotAvailable }
                    return try await SpacesDeviceClient.openPortTunnel(remotePort: remotePort, context: context)
                }, onConnectionCountChange: onConnectionCount)
        }, describeLocalProcess: { [self] port in await describeLocalHolder(ofPort: port) })

    private enum PortsError: LocalizedError {
        case deviceNotAvailable
        var errorDescription: String? { "That device is not available." }
    }

    // MARK: - Forwarding

    /// Forwards `deviceID`'s loopback `remotePort` to this Mac, for a link click in that device's terminal.
    func forward(deviceID: String, remotePort: Int, localPort: Int?) async -> SpacesPortForwardOutcome {
        await forwardManager.forward(
            key: SpacesPortForwardKey(deviceID: deviceID, remotePort: remotePort), deviceName: deviceName(deviceID: deviceID), localPort: localPort)
    }

    func stopForwards(deviceID: String) { forwardManager.stopForwards(ofDevice: deviceID) }

    func stopAllForwards() { forwardManager.stopAll() }

    private func deviceName(deviceID: String) -> String {
        guard let section = host.deviceModel.deviceSections.first(where: { $0.deviceID == deviceID }) else { return "That device" }
        return section.isLocal ? ResourcesController.localDeviceTitle : section.deviceName
    }

    private func requestContext(deviceID: String) -> DeviceRequestContext? {
        guard let record = host.automationDeviceRecord(deviceID: deviceID) else { return nil }
        return DeviceRequestContext(device: record, clientApp: SpacesDeviceClient.macOSClientApp(appVersion: AppVersion.short))
    }

    /// The process holding a local port, read from this Mac's own daemon so it can be named with its
    /// workspace the way the pane names it (`node (spaces / main / web)`).
    private func describeLocalHolder(ofPort port: Int) async -> String? {
        let localID = host.deviceModel.localDeviceID
        guard let context = requestContext(deviceID: localID),
            let ports = try? await SpacesBlockingIOThread.run(
                name: "spaces.ports.holder", { try SpacesDeviceClient.listListeningPorts(context: context) })
        else { return nil }
        let overview = host.deviceModel.deviceSections.first { $0.deviceID == localID }?.overview
        guard
            let row = SpacesDevicePortRow.rows(deviceID: localID, deviceName: Self.thisDeviceName, ports: ports, overview: overview).first(where: {
                $0.port == port
            })
        else { return nil }
        return row.workspacePath.map { "\(row.processName) (\($0))" } ?? row.processName
    }

    // MARK: - Presentation

    /// Presents the pane, or when it is already showing, brings it up to date with the host's devices.
    /// Navigation cleanup runs only on entry: the host re-invokes this on every device update.
    func showPortsDetail() {
        if !host.showingPorts {
            host.projectForms.clearActiveAddFormStateAndCloseWindows()
            host.stopWorkspaceSetupDetailRefreshTimer()
            host.presentDetailPane(.ports)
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
            startPolling()
            observationGeneration &+= 1
            observeForwards(generation: observationGeneration)
        }
        render()
    }

    /// Another pane replaced this one: the views, the listings, and the polling go. Forwards stay open.
    func paneDidHide() {
        pollTask?.cancel()
        pollTask = nil
        pane = nil
        listings = [:]
        observationGeneration &+= 1
    }

    private func installPane() {
        host.clearWorkspaceDetailFooter()
        for view in host.detailContainer.subviews { view.removeFromSuperview() }
        host.detailContainer.wantsLayer = true
        bindAppearanceReactiveLayer(host.detailContainer) { [unowned host] view in
            view.layer?.backgroundColor = host.sidebar.sidebarPanelBackgroundColor().cgColor
        }
        let pane = PortsPaneView()
        pane.onOpenForward = { [weak self] key in self?.openForward(key) }
        pane.onChangePort = { [weak self] key in self?.askForLocalPort(for: key) }
        pane.onStopForward = { [weak self] key in self?.forwardManager.stop(key) }
        pane.onListingAction = { [weak self] row in self?.performListingAction(row) }
        showScrollableDetailStack(pane.stack, in: host.detailContainer)
        self.pane = pane
    }

    /// Repaints whenever a forward appears, goes, or changes its connection count.
    ///
    /// One observation chain per pane visit: `withObservationTracking` fires once, so each firing
    /// re-registers, and a chain from an earlier visit stops at its next firing because its generation
    /// is stale. Without that, every visit would add a chain that never ends.
    private func observeForwards(generation: UInt64) {
        guard pane != nil, generation == observationGeneration else { return }
        withObservationTracking {
            _ = forwardManager.forwards
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, generation == self.observationGeneration else { return }
                self.render()
                self.observeForwards(generation: generation)
            }
        }
    }

    private func render() {
        guard let pane else { return }
        let devices = host.deviceModel.deviceSections.filter { $0.loadState == .loaded }.map { section in
            PortsPaneContent.DeviceListing(
                deviceID: section.deviceID, name: section.isLocal ? ResourcesController.localDeviceTitle : section.deviceName,
                isLocal: section.isLocal, rows: listings[section.deviceID])
        }
        pane.update(PortsPaneContent.make(forwards: forwardManager.forwards, devices: devices, thisDevice: Self.thisDeviceName))
    }

    // MARK: - Polling

    private func startPolling() {
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.refreshListings()
                try? await Task.sleep(for: .seconds(Self.pollSeconds))
            }
        }
    }

    /// Asks every connected, wire-compatible device what it listens on. A device that fails to answer
    /// keeps its previous listing until the next poll.
    private func refreshListings() async {
        let targets: [(deviceID: String, name: String, overview: SpacesDeviceOverviewPayload?, context: DeviceRequestContext)] = host.deviceModel
            .deviceSections.compactMap { section in
                guard section.loadState == .loaded, host.deviceCompatibility(forDeviceID: section.deviceID)?.isCompatible != false,
                    let context = requestContext(deviceID: section.deviceID)
                else { return nil }
                return (section.deviceID, section.isLocal ? ResourcesController.localDeviceTitle : section.deviceName, section.overview, context)
            }
        let results = await withTaskGroup(of: (String, [SpacesDevicePortRow]?).self) { group in
            for target in targets {
                group.addTask {
                    let ports = try? await SpacesBlockingIOThread.run(name: "spaces.ports.poll") {
                        try SpacesDeviceClient.listListeningPorts(context: target.context)
                    }
                    return (
                        target.deviceID,
                        ports.map {
                            SpacesDevicePortRow.rows(deviceID: target.deviceID, deviceName: target.name, ports: $0, overview: target.overview)
                        }
                    )
                }
            }
            var collected: [(String, [SpacesDevicePortRow]?)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        guard !Task.isCancelled, pane != nil else { return }
        for (deviceID, rows) in results { if let rows { listings[deviceID] = rows } }
        let connected = Set(targets.map(\.deviceID))
        listings = listings.filter { connected.contains($0.key) }
        render()
    }

    // MARK: - Actions

    private func openForward(_ key: SpacesPortForwardKey) {
        guard let forward = forwardManager.forward(for: key) else { return }
        openInBrowser(forward.rewritten(Self.url(port: key.remotePort)))
    }

    private func performListingAction(_ row: PortsPaneContent.ListingRow) {
        if row.isLocalDevice {
            openInBrowser(Self.url(port: row.port))
            return
        }
        let key = SpacesPortForwardKey(deviceID: row.deviceID, remotePort: row.port)
        let opensAfterForwarding = row.action == .open
        Task { @MainActor [weak self] in
            guard let self else { return }
            handle(await forwardManager.forward(key: key, deviceName: row.deviceName), opensAfterForwarding: opensAfterForwarding)
        }
    }

    private func askForLocalPort(for key: SpacesPortForwardKey) {
        guard let forward = forwardManager.forward(for: key) else { return }
        let alert = NSAlert()
        alert.messageText = "Change port"
        alert.informativeText = "Open \(forward.deviceName)'s \(key.remotePort) on this Mac at port:"
        let field = NSTextField(string: "\(forward.localPort)")
        field.frame = NSRect(x: 0, y: 0, width: 120, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Change").keyEquivalent = "\r"
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let port = Int(field.stringValue.trimmingCharacters(in: .whitespaces)), (1...65_535).contains(port) else {
            present(title: "Not a port number", message: "Enter a number from 1 to 65535.")
            return
        }
        guard port != forward.localPort else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            handle(await forwardManager.forward(key: key, deviceName: forward.deviceName, localPort: port), opensAfterForwarding: false)
        }
    }

    private func handle(_ outcome: SpacesPortForwardOutcome, opensAfterForwarding: Bool) {
        switch outcome {
        case .forwarded(let forward): if opensAfterForwarding { openInBrowser(forward.rewritten(Self.url(port: forward.key.remotePort))) }
        case .nothingListening(let deviceName, let remotePort):
            present(
                title: "Nothing to forward", message: SpacesPortForwardOutcome.nothingListeningMessage(deviceName: deviceName, remotePort: remotePort)
            )
        case .localPortInUse(let clash):
            let alert = NSAlert()
            alert.messageText = "Port \(clash.localPort) is in use"
            alert.informativeText = clash.message(thisDevice: Self.thisDeviceName)
            if let suggested = clash.suggestedLocalPort { alert.addButton(withTitle: "Use \(suggested) instead") }
            alert.addButton(withTitle: clash.suggestedLocalPort == nil ? "OK" : "Cancel")
            let response = alert.runModal()
            guard let suggested = clash.suggestedLocalPort, response == .alertFirstButtonReturn else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                handle(
                    await forwardManager.forward(key: clash.key, deviceName: clash.deviceName, localPort: suggested),
                    opensAfterForwarding: opensAfterForwarding)
            }
        case .failed(let message): present(title: "Couldn't forward the port", message: message)
        }
    }

    private func present(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private static func url(port: Int) -> URL { URL(string: "http://localhost:\(port)/")! }

    private func openInBrowser(_ url: URL) { _ = TerminalArtifactHandlerRegistry.defaultRegistry().open(url, as: .webURL) }
}
