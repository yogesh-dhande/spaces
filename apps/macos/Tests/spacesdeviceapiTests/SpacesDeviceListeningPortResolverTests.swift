import Foundation
import Testing

@testable import spacesdeviceapi
@testable import spacesdevicecore
@testable import spacesterminalcore

@Suite struct SpacesDeviceListeningPortResolverTests {
    /// 500 and 501 run under shell 400 of session "terminal-a"; 900 runs under shell 800 of a
    /// workspace-less session; 700 hangs off launchd and belongs to no terminal.
    private let parents: [Int32: Int32] = [500: 400, 501: 500, 400: 1, 900: 800, 800: 1, 700: 1, 1: 0]
    private let terminals = [
        SpacesDeviceListeningPortResolver.TerminalShell(sessionID: "terminal-a", workspaceID: "workspace-a", shellProcessID: 400),
        SpacesDeviceListeningPortResolver.TerminalShell(sessionID: "terminal-b", workspaceID: nil, shellProcessID: 800),
    ]

    private func resolve(_ sockets: [ListeningTCPSocket], excluding excluded: Set<Int32> = []) -> [SpacesDeviceListeningPort] {
        SpacesDeviceListeningPortResolver.resolve(
            sockets: sockets, terminals: terminals, excludedProcessIDs: excluded, parentPID: { self.parents[$0] })
    }

    @Test func testProcessInsideATerminalIsAttributedToItsSessionAndWorkspace() {
        let ports = resolve([ListeningTCPSocket(port: 3000, processID: 501, processName: "node")])
        #expect(
            ports == [
                SpacesDeviceListeningPort(
                    port: 3000, processID: 501, processName: "node", terminalSessionID: "terminal-a", workspaceID: "workspace-a")
            ])
    }

    @Test func testWorkspaceLessTerminalKeepsItsSessionWithoutAWorkspace() {
        let ports = resolve([ListeningTCPSocket(port: 4000, processID: 900, processName: "python3")])
        #expect(ports.first?.terminalSessionID == "terminal-b")
        #expect(ports.first?.workspaceID == nil)
    }

    @Test func testDetachedProcessHasNoTerminal() {
        let ports = resolve([ListeningTCPSocket(port: 5432, processID: 700, processName: "postgres")])
        #expect(ports == [SpacesDeviceListeningPort(port: 5432, processID: 700, processName: "postgres")])
    }

    @Test func testSpacesOwnProcessesAreExcluded() {
        let ports = resolve(
            [
                ListeningTCPSocket(port: 9000, processID: 42, processName: "spacesd"),
                ListeningTCPSocket(port: 8080, processID: 700, processName: "caddy"),
            ], excluding: [42, 700])
        #expect(ports.isEmpty)
    }

    @Test func testOnePortListedOncePreferringTheEntryInsideATerminal() {
        let ports = resolve([
            ListeningTCPSocket(port: 3000, processID: 700, processName: "node"), ListeningTCPSocket(port: 3000, processID: 501, processName: "node"),
            ListeningTCPSocket(port: 3000, processID: 700, processName: "node"),
        ])
        #expect(ports.count == 1)
        #expect(ports.first?.processID == 501)
        #expect(ports.first?.terminalSessionID == "terminal-a")
    }

    @Test func testUnattributedListenerIsKeptAndLosesToAnAttributedOneOnTheSamePort() {
        let alone = resolve([ListeningTCPSocket(port: 5432, processID: nil, processName: nil)])
        #expect(alone == [SpacesDeviceListeningPort(port: 5432, processID: nil, processName: nil)])
        let both = resolve([
            ListeningTCPSocket(port: 80, processID: nil, processName: nil), ListeningTCPSocket(port: 80, processID: 700, processName: "caddy"),
        ])
        #expect(both.map(\.processID) == [700])
    }

    @Test func testDuplicatePortWithoutTerminalsKeepsTheLowestProcessID() {
        let ports = resolve([
            ListeningTCPSocket(port: 80, processID: 900_000, processName: "a"), ListeningTCPSocket(port: 80, processID: 700, processName: "b"),
        ])
        #expect(ports.map(\.processID) == [700])
    }

    @Test func testResultIsSortedByPort() {
        let ports = resolve([
            ListeningTCPSocket(port: 9000, processID: 700, processName: "a"), ListeningTCPSocket(port: 80, processID: 700, processName: "a"),
            ListeningTCPSocket(port: 3000, processID: 700, processName: "a"),
        ])
        #expect(ports.map(\.port) == [80, 3000, 9000])
    }
}
