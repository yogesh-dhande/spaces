import SwiftUI
import spacesdevicecore

/// Settings > Ports: forwards open on this iPhone, then each connected device's listening ports.
struct PortsView: View {
    @Bindable var model: SpacesMobileAppModel
    @State private var listings: [String: [SpacesDeviceListeningPort]] = [:]
    @State private var notice: String?
    @State private var safariURL: PortsSafariLink?
    @State private var clashPrompt: PortsClashPrompt?
    @State private var customPortRow: SpacesDevicePortRow?
    @State private var customPortText = ""

    /// A Forward or Open that found its local port taken, kept with what to retry.
    private struct PortsClashPrompt: Identifiable {
        let row: SpacesDevicePortRow
        let clash: SpacesPortForwardClash
        let thenOpen: Bool
        var id: String { "\(row.id):\(clash.localPort)" }
    }

    private struct PortsSafariLink: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private var manager: SpacesPortForwardManager { model.portForwarding.manager }

    var body: some View {
        List {
            if !manager.forwards.isEmpty { forwardsSection }
            ForEach(model.portsScreenDevices, id: \.id) { device in deviceSection(device) }
            Text("Ports stay open until you stop them or leave Spaces. Swipe a port to forward it at a different number.").font(.system(size: 12))
                .foregroundStyle(Theme.mutedSecondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top, 2)
                .plainRow()
        }.listStyle(.plain).scrollContentBackground(.hidden).background(Theme.bg.ignoresSafeArea()).navigationTitle("Ports").tint(Theme.accent)
            .accessibilityIdentifier("settings.ports").task {
                // Polled while the screen is visible; the task ends with the screen.
                while !Task.isCancelled {
                    await refreshListings()
                    try? await Task.sleep(for: .seconds(5))
                }
            }.alert("Ports", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(notice ?? "")
            }.alert(
                clashPrompt?.clash.iPhoneTitle ?? "", isPresented: Binding(get: { clashPrompt != nil }, set: { if !$0 { clashPrompt = nil } }),
                presenting: clashPrompt
            ) { prompt in
                if let suggested = prompt.clash.suggestedLocalPort {
                    Button("Use \(suggested)") { Task { await forward(prompt.row, localPort: suggested, thenOpen: prompt.thenOpen) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: { prompt in
                Text(prompt.clash.iPhoneMessage)
            }.alert("Forward at another port", isPresented: Binding(get: { customPortRow != nil }, set: { if !$0 { customPortRow = nil } })) {
                TextField("Port on this iPhone", text: $customPortText).keyboardType(.numberPad)
                Button("Forward") {
                    if let row = customPortRow, let port = Int(customPortText), (1...65535).contains(port) {
                        Task { await forward(row, localPort: port, thenOpen: false) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Choose the port to listen on this iPhone.")
            }.fullScreenCover(item: $safariURL) { link in TerminalSafariView(url: link.url) }
    }

    private var forwardsSection: some View {
        Group {
            HeaderBand {
                Text("Open on this iPhone").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
            }.plainRow()
            ForEach(manager.forwards, id: \.key) { forward in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("localhost:\(forward.localPort)").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                        Text(detail(forward)).font(.system(size: 12)).foregroundStyle(Theme.mutedSecondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button("Stop") { manager.stop(forward.key) }.font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent).buttonStyle(
                        .plain)
                }.padding(.vertical, 10).padding(.horizontal, 20).plainRow()
            }
        }
    }

    private func detail(_ forward: SpacesPortForward) -> String {
        forward.isMoved
            ? "\(forward.deviceName):\(forward.key.remotePort) · \(forward.key.remotePort) was taken"
            : "\(forward.deviceName):\(forward.key.remotePort)"
    }

    private func deviceSection(_ device: (id: String, name: String, overview: SpacesDeviceOverviewPayload)) -> some View {
        let rows = SpacesDevicePortRow.rows(deviceID: device.id, deviceName: device.name, ports: listings[device.id] ?? [], overview: device.overview)
        return Group {
            HeaderBand {
                Text(device.name).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
            }.plainRow()
            if rows.isEmpty {
                Text("No listening ports").font(.system(size: 13)).foregroundStyle(Theme.mutedSecondary).padding(.vertical, 10).padding(
                    .horizontal, 20
                ).plainRow()
            }
            ForEach(rows, id: \.id) { row in portRow(row) }
        }
    }

    private func portRow(_ row: SpacesDevicePortRow) -> some View {
        let isForwarded = manager.forwards.contains { $0.key == SpacesPortForwardKey(deviceID: row.deviceID, remotePort: row.port) }
        let action = row.listingAction(isForwarded: isForwarded)
        return HStack(spacing: 10) {
            Text("\(row.port)").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text).monospacedDigit().frame(
                width: 52, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.processName).font(.system(size: 13)).foregroundStyle(Theme.text).lineLimit(1)
                Text(subtitle(row)).font(.system(size: 12)).foregroundStyle(Theme.mutedSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(action == .open ? "Open" : "Forward") { Task { await forward(row, localPort: nil, thenOpen: action == .open) } }.font(
                .system(size: 13, weight: .semibold)
            ).foregroundStyle(Theme.accent).buttonStyle(.plain)
        }.padding(.vertical, 10).padding(.horizontal, 20).plainRow().swipeActions(edge: .trailing) {
            Button("Other Port") {
                customPortText = ""
                customPortRow = row
            }.tint(Theme.accent)
        }
    }

    private func subtitle(_ row: SpacesDevicePortRow) -> String {
        let place = row.workspacePath ?? "not in a workspace"
        return row.isConfigured ? "\(place) · configured" : place
    }

    private func refreshListings() async {
        for device in model.portsScreenDevices {
            if let ports = try? await model.listListeningPorts(deviceID: device.id) { listings[device.id] = ports }
        }
    }

    private func forward(_ row: SpacesDevicePortRow, localPort: Int?, thenOpen: Bool) async {
        switch await model.forwardPort(deviceID: row.deviceID, remotePort: row.port, localPort: localPort) {
        case .forwarded(let forward):
            if thenOpen, let url = URL(string: "http://localhost:\(forward.localPort)/") { safariURL = PortsSafariLink(url: url) }
        case .nothingListening(let deviceName, let remotePort):
            notice = SpacesPortForwardOutcome.nothingListeningMessage(deviceName: deviceName, remotePort: remotePort)
        case .localPortInUse(let clash): clashPrompt = PortsClashPrompt(row: row, clash: clash, thenOpen: thenOpen)
        case .failed(let message): notice = message
        }
    }
}

extension View {
    /// A list row with no inset, separator or background of its own, so the bands keep the Settings look.
    fileprivate func plainRow() -> some View { listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear) }
}
