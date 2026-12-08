import Foundation
import Testing

@testable import spacesdevicecore
@testable import spacesterminalcore

@Suite struct ServiceTunnelProtocolTests {
    @Test func testOpenServiceTunnelRequestRoundTripsThroughDeviceAPICodec() throws {
        let payload = SpacesDeviceServiceTunnelRequest(workspaceID: "workspace-1", serviceName: "web")
        let request = SpacesDeviceAPIRequest(command: .openServiceTunnel(payload), authToken: "token")

        let decoded = try SpacesDeviceAPICodec.decodeRequest(SpacesDeviceAPICodec.encodeRequest(request))

        #expect(decoded == request)
        #expect(decoded.commandName == "openServiceTunnel")
    }

    @Test func testOpenServiceTunnelHijacksTheConnection() {
        let payload = SpacesDeviceServiceTunnelRequest(workspaceID: "workspace-1", serviceName: "web")
        let command = SpacesDeviceAPICommand.openServiceTunnel(payload)

        #expect(command.isTunnelCommand)
        #expect(command.hijacksConnection)
        #expect(!(command.isSubscriptionCommand))
    }

    @Test func testOpenPortTunnelRequestRoundTripsAndHijacksTheConnection() throws {
        let command = SpacesDeviceAPICommand.openPortTunnel(SpacesDevicePortTunnelRequest(port: 3000))
        let request = SpacesDeviceAPIRequest(command: command, authToken: "token")

        let decoded = try SpacesDeviceAPICodec.decodeRequest(SpacesDeviceAPICodec.encodeRequest(request))

        #expect(decoded == request)
        #expect(decoded.commandName == "openPortTunnel")
        #expect(command.isTunnelCommand)
        #expect(command.hijacksConnection)
        #expect(!(command.isSubscriptionCommand))
    }

    @Test func testServiceNotRunningErrorResponseRoundTripsThroughDeviceAPICodec() throws {
        let response = SpacesDeviceAPIResponse(ok: false, message: "service is not running", errorCode: .serviceNotRunning)

        let decoded = try SpacesDeviceAPICodec.decodeResponse(SpacesDeviceAPICodec.encodeResponse(response))

        #expect(decoded == response)
        #expect(decoded.errorCode == .serviceNotRunning)
    }
}
