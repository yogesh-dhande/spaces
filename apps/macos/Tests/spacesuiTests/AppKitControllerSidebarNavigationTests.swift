import Testing

@testable import spacesui

@Suite struct AppKitControllerSidebarNavigationTests {
    @Test func clearingSelectionForAutomationsKeepsTheAutomationsPane() {
        #expect(AppKitController.sidebarClearedSelectionPresentsPlaceholder(showingAlerts: false, showingAutomations: true) == false)
    }

    @Test func clearingSelectionForAlertsKeepsTheAlertsPane() {
        #expect(AppKitController.sidebarClearedSelectionPresentsPlaceholder(showingAlerts: true, showingAutomations: false) == false)
    }

    @Test func clearingSelectionWithNoPaneShowingFallsBackToThePlaceholder() {
        #expect(AppKitController.sidebarClearedSelectionPresentsPlaceholder(showingAlerts: false, showingAutomations: false))
    }

    @Test func downArrowFromAlertsSelectsAutomations() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a", "workspace-b"]), ("project-b", ["workspace-c"])], hiddenWorkspaceIDs: [],
            selectedProjectID: nil, selectedWorkspaceID: nil, showingAlerts: true, showingAutomations: false, direction: 1)

        #expect(target == .automations)
    }

    @Test func downArrowFromAlertsSelectsAutomationsWhenNoWorkspaces() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil, showingAlerts: true,
            showingAutomations: false, direction: 1)

        #expect(target == .automations)
    }

    @Test func upArrowFromAlertsStops() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a"])], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil,
            showingAlerts: true, showingAutomations: false, direction: -1)

        #expect(target == nil)
    }

    @Test func upArrowFromAutomationsSelectsAlerts() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a"])], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil,
            showingAlerts: false, showingAutomations: true, direction: -1)

        #expect(target == .alerts)
    }

    @Test func downArrowFromAutomationsSelectsResources() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a", "workspace-b"]), ("project-b", ["workspace-c"])], hiddenWorkspaceIDs: [],
            selectedProjectID: nil, selectedWorkspaceID: nil, showingAlerts: false, showingAutomations: true, direction: 1)

        #expect(target == .resources)
    }

    @Test func downArrowFromAutomationsSelectsResourcesWhenNoWorkspaces() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil, showingAlerts: false,
            showingAutomations: true, direction: 1)

        #expect(target == .resources)
    }

    @Test func upArrowFromResourcesSelectsAutomations() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a"])], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil,
            showingAlerts: false, showingAutomations: false, showingResources: true, direction: -1)

        #expect(target == .automations)
    }

    @Test func downArrowFromResourcesSelectsPorts() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a", "workspace-b"]), ("project-b", ["workspace-c"])], hiddenWorkspaceIDs: [],
            selectedProjectID: nil, selectedWorkspaceID: nil, showingAlerts: false, showingAutomations: false, showingResources: true, direction: 1)

        #expect(target == .ports)
    }

    @Test func downArrowFromResourcesSelectsPortsWhenNoWorkspaces() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil, showingAlerts: false,
            showingAutomations: false, showingResources: true, direction: 1)

        #expect(target == .ports)
    }

    @Test func upArrowFromPortsSelectsResources() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a"])], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil,
            showingAlerts: false, showingAutomations: false, showingPorts: true, direction: -1)

        #expect(target == .resources)
    }

    @Test func downArrowFromPortsSelectsUsage() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a"])], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil,
            showingAlerts: false, showingAutomations: false, showingPorts: true, direction: 1)

        #expect(target == .usage)
    }

    @Test func upArrowFromUsageSelectsPorts() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a"])], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil,
            showingAlerts: false, showingAutomations: false, showingUsage: true, direction: -1)

        #expect(target == .ports)
    }

    @Test func downArrowFromUsageSelectsPrompts() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a"])], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil,
            showingAlerts: false, showingAutomations: false, showingUsage: true, direction: 1)

        #expect(target == .prompts)
    }

    @Test func clearingSelectionForPortsKeepsThePortsPane() {
        #expect(
            AppKitController.sidebarClearedSelectionPresentsPlaceholder(showingAlerts: false, showingAutomations: false, showingPorts: true) == false)
    }

    @Test func upArrowFromPromptsSelectsUsage() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a"])], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil,
            showingAlerts: false, showingAutomations: false, showingPrompts: true, direction: -1)

        #expect(target == .usage)
    }

    @Test func downArrowFromPromptsSelectsSessions() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a"])], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil,
            showingAlerts: false, showingAutomations: false, showingPrompts: true, direction: 1)

        #expect(target == .sessions)
    }

    @Test func upArrowFromSessionsSelectsPrompts() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a"])], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil,
            showingAlerts: false, showingAutomations: false, showingSessions: true, direction: -1)

        #expect(target == .prompts)
    }

    @Test func downArrowFromSessionsSelectsFirstVisibleWorkspace() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a", "workspace-b"]), ("project-b", ["workspace-c"])], hiddenWorkspaceIDs: [],
            selectedProjectID: nil, selectedWorkspaceID: nil, showingAlerts: false, showingAutomations: false, showingSessions: true, direction: 1)

        #expect(target == .workspace("workspace-a"))
    }

    @Test func downArrowFromSessionsStopsWhenNoWorkspaces() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [], hiddenWorkspaceIDs: [], selectedProjectID: nil, selectedWorkspaceID: nil, showingAlerts: false,
            showingAutomations: false, showingSessions: true, direction: 1)

        #expect(target == nil)
    }

    @Test func clearingSelectionForSessionsKeepsTheSessionsPane() {
        #expect(
            AppKitController.sidebarClearedSelectionPresentsPlaceholder(
                showingAlerts: false, showingAutomations: false, showingResources: false, showingPrompts: false, showingSessions: true) == false)
    }

    @Test func clearingSelectionForPromptsKeepsThePromptsPane() {
        #expect(
            AppKitController.sidebarClearedSelectionPresentsPlaceholder(
                showingAlerts: false, showingAutomations: false, showingResources: false, showingPrompts: true) == false)
    }

    @Test func clearingSelectionForResourcesKeepsTheResourcesPane() {
        #expect(
            AppKitController.sidebarClearedSelectionPresentsPlaceholder(showingAlerts: false, showingAutomations: false, showingResources: true)
                == false)
    }

    @Test func upArrowFromFirstWorkspaceReturnsToSessions() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a", "workspace-b"]), ("project-b", ["workspace-c"])], hiddenWorkspaceIDs: [],
            selectedProjectID: "project-a", selectedWorkspaceID: "workspace-a", showingAlerts: false, showingAutomations: false, direction: -1)

        #expect(target == .sessions)
    }

    @Test func upArrowFromFirstWorkspaceReturnsToSessionsViaProjectFallback() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", []), ("project-b", [])], hiddenWorkspaceIDs: [], selectedProjectID: "project-a",
            selectedWorkspaceID: nil, showingAlerts: false, showingAutomations: false, direction: -1)

        #expect(target == .sessions)
    }

    @Test func arrowNavigationMovesAcrossProjectBoundariesUsingFlatVisibleOrder() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-1", ["project-1-a", "project-1-b"]), ("project-2", ["project-2-a"])], hiddenWorkspaceIDs: [],
            selectedProjectID: "project-1", selectedWorkspaceID: "project-1-b", showingAlerts: false, showingAutomations: false, direction: 1)

        #expect(target == .workspace("project-2-a"))
    }

    @Test func downArrowFromLastWorkspaceStopsAtEndOfList() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", ["workspace-a", "workspace-b"])], hiddenWorkspaceIDs: [], selectedProjectID: "project-a",
            selectedWorkspaceID: "workspace-b", showingAlerts: false, showingAutomations: false, direction: 1)

        #expect(target == nil)
    }

    @Test func collapsedProjectSelectionSkipsToNextVisibleWorkspace() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", []), ("project-b", ["workspace-b1"]), ("project-c", ["workspace-c1"])],
            hiddenWorkspaceIDs: [], selectedProjectID: "project-a", selectedWorkspaceID: "workspace-a1", showingAlerts: false,
            showingAutomations: false, direction: 1)

        #expect(target == .workspace("workspace-b1"))
    }

    @Test func projectSelectionFallsThroughToFirstHiddenWorkspaceWhenVisibleProjectsEnd() {
        let target = AppKitController.sidebarArrowSelectionTarget(
            visibleWorkspaceIDsByProject: [("project-a", []), ("project-b", [])], hiddenWorkspaceIDs: ["hidden-1", "hidden-2"],
            selectedProjectID: "project-b", selectedWorkspaceID: nil, showingAlerts: false, showingAutomations: false, direction: 1)

        #expect(target == .workspace("hidden-1"))
    }
}
