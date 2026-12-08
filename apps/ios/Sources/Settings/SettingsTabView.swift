import SwiftUI
import spacesterminalcore

enum SpacesMobileSettingsRoute: Hashable { case pairedDevices, ports }

/// Settings tab: connection, appearance, and version in the shared band language.
struct SettingsTabView: View {
    @Bindable var model: SpacesMobileAppModel
    @Environment(SubscriptionStore.self) private var subscription
    @State private var path: [SpacesMobileSettingsRoute] = []
    @AppStorage(AppAppearanceStorage.key) private var appearanceMode: AppAppearanceMode = .default
    @AppStorage(TerminalFontSizeStorage.key) private var terminalFontSize: TerminalFontSize = .default

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    settingsGroup("Connection") {
                        navigationRow(label: "Paired Devices", identifier: "settings.pairedDevices", destination: .pairedDevices) {
                            Text("\(model.pairedDevices.count)").font(.system(size: 12)).foregroundStyle(Theme.mutedSecondary).monospacedDigit()
                        }
                    }
                    settingsGroup("Ports") {
                        navigationRow(label: "Ports", identifier: "settings.ports.open", destination: .ports) {
                            Text("\(model.portForwarding.manager.forwards.count) open").font(.system(size: 12)).foregroundStyle(Theme.mutedSecondary)
                        }
                    }
                    notificationsGroup
                    SubscriptionSettingsSection(store: subscription)
                    appearanceGroup
                    demoModeGroup
                    settingsGroup("About") { versionRow }
                }.padding(.vertical, 12)
            }.scrollContentBackground(.hidden).background(Theme.bg.ignoresSafeArea()).navigationTitle("Settings").tint(Theme.accent)
                .navigationDestination(for: SpacesMobileSettingsRoute.self) { route in
                    switch route {
                    case .pairedDevices: PairedDevicesView(model: model)
                    case .ports: PortsView(model: model)
                    }
                }
        }.accessibilityIdentifier("tab.settings").onChange(of: model.isShowingPorts, initial: true) { _, isShowing in
            // `initial`: a request raised before this tab first appeared (Show Ports from a terminal
            // alert while Settings was never opened) would otherwise sit unconsumed with the flag stuck
            // true, and every later request would see no change.
            guard isShowing else { return }
            model.isShowingPorts = false
            if !path.contains(.ports) { path.append(.ports) }
        }.task { presentPairedDevicesIfRequested(model.isShowingConnectionSettings) }.onChange(of: model.isShowingConnectionSettings) {
            _, isShowing in presentPairedDevicesIfRequested(isShowing)
        }.onChange(of: path) { _, newPath in
            guard !newPath.contains(.pairedDevices), model.isShowingConnectionSettings else { return }
            model.isShowingConnectionSettings = false
            model.clearPendingPairingLink()
        }
    }

    /// Pairing links and auth recovery raise `isShowingConnectionSettings`; the root tab view
    /// switches to this tab and this pushes the Paired Devices screen.
    private func presentPairedDevicesIfRequested(_ isShowing: Bool) {
        guard isShowing, !path.contains(.pairedDevices) else { return }
        path.append(.pairedDevices)
    }

    private func settingsGroup(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            HeaderBand {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
            }
            VStack(spacing: 0) { content() }.padding(.top, 4)
        }.padding(.bottom, 14)
    }

    private func navigationRow(label: String, identifier: String, destination: SpacesMobileSettingsRoute, @ViewBuilder value: () -> some View)
        -> some View
    {
        Button {
            path.append(destination)
        } label: {
            HStack(spacing: 10) {
                settingsLabel(label)
                Spacer(minLength: 0)
                value()
                RowChevron()
            }.settingsRowPadding().contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier(identifier)
    }

    /// The two buzz toggles. When iOS notifications are denied the toggles are greyed and a row sends the
    /// user to iOS Settings; before the permission was ever asked (no pairing yet) they show normally.
    private var notificationsGroup: some View {
        let isDenied = model.push.isDenied
        return settingsGroup("Notifications") {
            if isDenied {
                HStack(spacing: 10) {
                    settingsLabel("Notifications are off in iOS Settings")
                    Spacer(minLength: 0)
                    Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }.font(
                        .system(size: 13, weight: .semibold)
                    ).foregroundStyle(Theme.accent).buttonStyle(.plain).accessibilityIdentifier("settings.notifications.openSettings")
                }.settingsRowPadding()
            }
            Toggle(isOn: Binding(get: { model.push.preferences.notifyBlocked }, set: { enabled in Task { await model.setNotifyBlocked(enabled) } })) {
                settingsLabel("Blocked agents")
            }.settingsRowPadding().tint(Theme.accent).disabled(isDenied).accessibilityIdentifier("settings.notifications.blocked")
            Toggle(isOn: Binding(get: { model.push.preferences.notifyFinished }, set: { enabled in Task { await model.setNotifyFinished(enabled) } }))
            { settingsLabel("Finished agents") }.settingsRowPadding().tint(Theme.accent).disabled(isDenied).accessibilityIdentifier(
                "settings.notifications.finished")
            Text(
                "Your phone buzzes for these about 10 seconds after they happen, unless you've already handled them. The app icon always counts every alert."
            ).font(.system(size: 12)).foregroundStyle(Theme.mutedSecondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20)
                .padding(.top, 2)
        }.task { await model.push.refreshAuthorization() }
    }

    /// Theme picker plus terminal font size picker, with a footer explaining the font size row.
    private var appearanceGroup: some View {
        settingsGroup("Appearance") {
            themeRow
            fontSizeRow
            Text("Terminal text size on this device. Larger text fits fewer columns.").font(.system(size: 12)).foregroundStyle(Theme.mutedSecondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top, 2)
        }
    }

    /// Demo Mode toggle plus its footer. Flipping it swaps the active client to the bundled sample data
    /// (or restores the real devices) and refreshes so the tabs repopulate immediately.
    private var demoModeGroup: some View {
        settingsGroup("Demo Mode") {
            Toggle(isOn: demoModeBinding) { settingsLabel("Demo Mode") }.settingsRowPadding().tint(Theme.accent).accessibilityIdentifier(
                "settings.demoMode")
            Text("Explore Spaces with sample data. Your paired devices are hidden until you turn this off.").font(.system(size: 12)).foregroundStyle(
                Theme.mutedSecondary
            ).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top, 2)
        }
    }

    private var demoModeBinding: Binding<Bool> {
        Binding(
            get: { model.isDemoModeEnabled },
            set: { enabled in
                model.setDemoMode(enabled)
                Task { await model.refresh() }
            })
    }

    private var themeRow: some View {
        HStack(spacing: 10) {
            settingsLabel("Theme")
            Spacer(minLength: 0)
            Picker("Theme", selection: $appearanceMode) {
                ForEach(AppAppearanceMode.allCases, id: \.self) { mode in Text(mode.displayName).tag(mode) }
            }.pickerStyle(.menu).labelsHidden().tint(Theme.mutedSecondary)
        }.settingsRowPadding().accessibilityIdentifier("settings.theme")
    }

    private var fontSizeRow: some View {
        HStack(spacing: 10) {
            settingsLabel("Font Size")
            Spacer(minLength: 0)
            Picker("Font Size", selection: $terminalFontSize) {
                ForEach(TerminalFontSize.allCases, id: \.self) { size in Text(size.displayName).tag(size) }
            }.pickerStyle(.menu).labelsHidden().tint(Theme.mutedSecondary)
        }.settingsRowPadding().accessibilityIdentifier("settings.terminalFontSize")
    }

    private var versionRow: some View {
        HStack(spacing: 10) {
            settingsLabel("Version")
            Spacer(minLength: 0)
            Text(versionString).font(.system(size: 12)).foregroundStyle(Theme.mutedSecondary).monospacedDigit()
        }.settingsRowPadding().accessibilityIdentifier("settings.version")
    }

    private var versionString: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

    private func settingsLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text).lineLimit(1)
    }
}

extension View {
    fileprivate func settingsRowPadding() -> some View {
        padding(.vertical, 10).padding(.horizontal, 20).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Pushes the existing devices content with the model's connection plumbing.
struct PairedDevicesView: View {
    let model: SpacesMobileAppModel

    var body: some View {
        ConnectionSettingsView(
            initialSettings: model.settings, initialPairingLink: model.pendingPairingLink, pairedDevices: model.pairedDevices,
            activeDeviceID: model.activeDeviceID, noticeMessage: model.connectionNotice, isDemoMode: model.isDemoModeEnabled,
            onPairingLinkConsumed: { model.clearPendingPairingLink() },
            onSelectDevice: { deviceID in
                model.selectDevice(id: deviceID)
                Task { await model.refresh() }
            }, onRemoveDevice: { deviceID in model.removeDevice(id: deviceID) },
            onRenameDevice: { deviceID, name in model.renameDevice(id: deviceID, name: name) }
        ) { settings, deviceName in
            model.applyConnectionSettings(settings, deviceName: deviceName)
            Task { await model.refresh() }
        }
    }
}
