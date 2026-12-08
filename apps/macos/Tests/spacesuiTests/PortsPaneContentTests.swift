import Testing
import spacesdevicecore

@testable import spacesui

struct PortsPaneContentTests {
    private func row(_ device: String, _ port: Int, process: String = "node", path: String? = nil, configured: Bool = false) -> SpacesDevicePortRow {
        SpacesDevicePortRow(deviceID: device, deviceName: device, port: port, processName: process, workspacePath: path, isConfigured: configured)
    }

    private func devbox(_ rows: [SpacesDevicePortRow]?) -> PortsPaneContent.DeviceListing {
        .init(deviceID: "devbox", name: "devbox", isLocal: false, rows: rows)
    }

    private func mac(_ rows: [SpacesDevicePortRow]?) -> PortsPaneContent.DeviceListing {
        .init(deviceID: "local", name: "Mac", isLocal: true, rows: rows)
    }

    @Test func aRemotePortThatIsNotForwardedOrConfiguredOffersForward() {
        let content = PortsPaneContent.make(forwards: [], devices: [devbox([row("devbox", 8080, process: "python3")])], thisDevice: "this Mac")
        #expect(content.listing.map(\.action) == [.forward])
        #expect(content.listing.first?.workspace == "not in a workspace")
    }

    @Test func thisMacsOwnPortsConfiguredPortsAndForwardedPortsOfferOpen() {
        let forward = SpacesPortForward(key: .init(deviceID: "devbox", remotePort: 5173), deviceName: "devbox", localPort: 5173)
        let content = PortsPaneContent.make(
            forwards: [forward],
            devices: [devbox([row("devbox", 3000, configured: true), row("devbox", 5173), row("devbox", 5432)]), mac([row("local", 4321)])],
            thisDevice: "this Mac")
        #expect(content.listing.map(\.action) == [.open, .open, .forward, .open])
        #expect(content.listing.filter(\.isConfigured).map(\.port) == [3000])
    }

    @Test func thisMacIsListedLastUnderItsOwnName() {
        let content = PortsPaneContent.make(
            forwards: [], devices: [mac([row("local", 4321)]), devbox([row("devbox", 3000)])], thisDevice: "this Mac")
        #expect(content.listing.map(\.deviceName) == ["devbox", "this Mac"])
    }

    @Test func thisMacsListingOmitsTheListenersTheAppOpenedForForwards() {
        let forward = SpacesPortForward(key: .init(deviceID: "devbox", remotePort: 5173), deviceName: "devbox", localPort: 5173)
        let content = PortsPaneContent.make(
            forwards: [forward], devices: [mac([row("local", 5173, process: "SpacesApp"), row("local", 4321)])], thisDevice: "this Mac")
        #expect(content.listing.map(\.port) == [4321])
    }

    @Test func aForwardShowsWhatTheDeviceStillReportsOnItsPort() {
        let forward = SpacesPortForward(key: .init(deviceID: "devbox", remotePort: 5173), deviceName: "devbox", localPort: 5173, connectionCount: 2)
        let content = PortsPaneContent.make(
            forwards: [forward], devices: [devbox([row("devbox", 5173, process: "vite", path: "spaces-web / main / dev")])], thisDevice: "this Mac")
        #expect(content.forwards.first?.localhost == "localhost:5173")
        #expect(content.forwards.first?.detail == "devbox:5173 · vite · spaces-web / main / dev")
        #expect(content.forwards.first?.connections == "2 connections")
        #expect(content.forwards.first?.movedNote == nil)
    }

    @Test func aMovedForwardSaysWhyAndAnIdleOneSaysIdle() {
        let forward = SpacesPortForward(key: .init(deviceID: "devbox", remotePort: 4321), deviceName: "devbox", localPort: 4322)
        let content = PortsPaneContent.make(forwards: [forward], devices: [devbox(nil)], thisDevice: "this Mac")
        #expect(content.forwards.first?.localhost == "localhost:4322")
        #expect(content.forwards.first?.movedNote == "4321 is in use on this Mac")
        #expect(content.forwards.first?.connections == "idle")
        #expect(content.forwards.first?.detail == "devbox:4321")
    }

    @Test func aDeviceThatHasNotAnsweredIsReportedAsPending() {
        let content = PortsPaneContent.make(forwards: [], devices: [devbox(nil), mac([])], thisDevice: "this Mac")
        #expect(content.pendingDeviceNames == ["devbox"])
    }

    @Test func connectionCountsReadAsIdleOneOrMany() {
        #expect(PortsPaneContent.connectionsText(0) == "idle")
        #expect(PortsPaneContent.connectionsText(1) == "1 connection")
        #expect(PortsPaneContent.connectionsText(3) == "3 connections")
    }
}
