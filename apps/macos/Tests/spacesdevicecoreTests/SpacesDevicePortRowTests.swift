import Foundation
import Testing
import spacesterminalcore

@testable import spacesdevicecore

struct SpacesDevicePortRowTests {
    private func session(id: String) -> SpacesDeviceTerminalSessionSummary {
        SpacesDeviceTerminalSessionSummary(
            id: id, title: "shell", workingDirectory: "/tmp", shell: "/bin/zsh", command: nil, state: .running, backend: .ghosttyEmbedded,
            lifetimePolicy: .persistent, servicePID: 1, childPID: 2, workspaceID: "ws", workspaceTitle: "Workspace", projectID: "project",
            projectName: "spaces", createdAt: "2026-10-15T09:00:00Z", updatedAt: "2026-10-15T09:00:00Z", isControlAvailable: true,
            isSubscriptionAvailable: true, attachmentSnapshot: .init())
    }

    private func overview(assignedPorts: [SpacesDeviceAssignedPort] = []) -> SpacesDeviceOverviewPayload {
        let workspace = SpacesDeviceWorkspaceSummary(
            id: "ws", projectID: "project", projectName: "spaces", branch: "main", baseBranch: nil, dir: "/tmp/spaces", isRunning: true,
            isHidden: false, isDefault: false, hasTrackedRuntimeIndicators: false, assignedPorts: assignedPorts,
            terminalRows: [
                SpacesDeviceWorkspaceTerminalRow(
                    id: "terminal-window:1", workspaceID: "ws", title: "web", workingDirectory: "/tmp", sessionID: "s1", runState: .running,
                    canOpenTerminal: true)
            ])
        return SpacesDeviceOverviewPayload(
            workspaces: [workspace], sessions: [session(id: "s1")],
            daemonStatus: TerminalServiceDaemonStatus(version: "test", installedVersion: nil, certificateFingerprint: nil, activeSessionCount: 0))
    }

    private func rows(_ ports: [SpacesDeviceListeningPort], overview: SpacesDeviceOverviewPayload?) -> [SpacesDevicePortRow] {
        SpacesDevicePortRow.rows(deviceID: "devbox", deviceName: "devbox", ports: ports, overview: overview)
    }

    @Test func aPortStartedInATerminalIsNamedByProjectWorkspaceAndTerminal() {
        let result = rows(
            [SpacesDeviceListeningPort(port: 4321, processID: 9, processName: "node", terminalSessionID: "s1", workspaceID: "ws")],
            overview: overview())
        #expect(result.first?.workspacePath == "spaces / main / web")
        #expect(result.first?.isConfigured == false)
    }

    @Test func aPortOutsideEveryTerminalHasNoWorkspacePath() {
        let result = rows([SpacesDeviceListeningPort(port: 5432, processID: 9, processName: "postgres")], overview: overview())
        #expect(result.first?.workspacePath == nil)
    }

    @Test func aConfiguredServicePortIsMarkedAndNamedByItsService() {
        let configured = overview(assignedPorts: [SpacesDeviceAssignedPort(name: "api", port: 3000)])
        let result = rows([SpacesDeviceListeningPort(port: 3000, processID: 9, processName: "node")], overview: configured)
        #expect(result.first?.isConfigured == true)
        #expect(result.first?.workspacePath == "spaces / main / api")
    }

    @Test func rowsComeInPortOrderAndWorkWithoutAnOverview() {
        let result = rows(
            [
                SpacesDeviceListeningPort(port: 8080, processID: 1, processName: "b"),
                SpacesDeviceListeningPort(port: 3000, processID: 2, processName: "a"),
            ], overview: nil)
        #expect(result.map(\.port) == [3000, 8080])
        #expect(result.allSatisfy { $0.workspacePath == nil && !$0.isConfigured })
    }

    @Test func aListenerWithoutAnInspectableProcessIsNamedUnknown() {
        let rows = SpacesDevicePortRow.rows(
            deviceID: "d", deviceName: "devbox", ports: [SpacesDeviceListeningPort(port: 5432, processID: nil, processName: nil)], overview: nil)
        #expect(rows.map(\.processName) == [SpacesDevicePortRow.unknownProcessName])
    }
}
