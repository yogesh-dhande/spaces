import ArgumentParser
import Foundation
import spacesclientcore
import spacesdeviceapi
import spacesdevicecore
import spacesterminalcore
import workspacecore

#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

public struct SpacesCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "spaces", abstract: "Workspace registration, runtime, and coding-agent lifecycle commands for Spaces.",
        discussion: """
            Notes:
              - Explicit `SPACES_DB_PATH` overrides the default database location.
              - Repo-local development builds default to a per-worktree profile under ~/.spaces-dev/profiles/spaces.
              - Installed or non-dev builds default to ~/.spaces/spaces.db.
              - Runtime state defaults to <profile-root>/runtime unless `SPACES_RUNTIME_DIR` overrides it.
              - The running spacesd owns profile schema upgrades. If a staged helper requires a newer schema, run `spaces daemon apply-update` so the daemon updates in place without stopping its sessions.
              - Workspace start/stop/restart default to the deepest workspace containing the current directory; pass --workspace to override (and always for --device). Agent signal defaults workspace/session IDs from Spaces terminal environment.
              - `project list`/`create`, `workspace list`, and `workspace create`/`start`/`stop`/`restart` accept `--device <name-or-id>` to read or act on a paired device; the discovery listings read the device's overview. Omitting `--device` targets this device's spacesd daemon.
              - `project create` registers a project from `--dir` (the root of a repository's main checkout, or any folder outside git) or `--git-url` (cloned by the daemon). It imports the repository's spaces.yaml when present and creates the default workspace without starting it. A relative `--dir` resolves against the current directory; with `--device` it must be absolute or start with ~, which the device expands against its own home.
              - `workspace start` waits for pending/running setup to complete and fails with the setup error if setup failed. It is convergent: it launches whichever configured processes are not already running (a never-started one launches fresh, an exited one restarts) and leaves already-running processes, ad hoc terminals, and coding-agent sessions untouched; a workspace whose configured processes are all already running succeeds as a no-op. Windows open without activating the app.
              - `workspace stop` stops a workspace: the daemon terminates its processes and terminal sessions. A running Spaces app closes that workspace's panes and tracked browser tabs when it sees the transition, the same cleanup the app's own Stop gets; with no app running, the tracked tabs stay open.
              - `workspace restart` runs the stop script, then relaunches every configured process (running or not) in place, keeping each one's identity across the swap. Ad hoc terminals, coding-agent sessions, and running automations are left untouched.
              - `terminal stop <session>` ends one terminal session on this machine the way stopping its runtime target in the app does: the daemon tears the session down, its row disappears, and its pane closes. A session that has already ended is refused.
              - Agent events stay explicit. Workspace runtime commands do not imply agent lifecycle. `agent signal <event>` records those lifecycle transitions for the current Spaces terminal session, or no-ops outside one.
              - `agent list`/`agent status` report coding-agent sessions with status, the first line of the agent's brief, project/workspace context, and a spaces://terminal deep link. `agent brief write [markdown]` replaces the agent's brief, a markdown status page Spaces shows beside its terminal (markdown read from stdin when omitted; empty clears it); `agent brief read` prints it and `agent brief clear` removes it. `status` and `brief` default the session to SPACES_TERMINAL_TRACKING_ID.
              - `agent spawn --command <cmd>` starts a supported coding agent (\(CodingAgent.commandListText)) in a new terminal and blocks until the detected agent is ready for input: its foreground kind is identified and its TUI enables bracketed paste (not until a hook signal — a promptless Codex never signals). It delivers no prompt — the orchestrator sends the prompt with `terminal send text --submit` and confirms work with `terminal tail`/`agent status`. It auto-subscribes the current terminal once the child has an agent row. `agent kill <session>` terminates the session, and `agent subscribe`/`unsubscribe <session>` record a watch edge (subscriber defaults to SPACES_TERMINAL_TRACKING_ID). Keystrokes go to a child through `terminal send`; agent status comes only from the agent's own signals, so sending input never moves it.
              - `agent spawn`/`list`/`status`/`brief`/`kill`/`subscribe`/`unsubscribe` accept `--device <name-or-id>` to act on a paired device; remote `spawn` requires `--workspace`, auto-subscribes the current terminal to the remote child, and remote `kill` works before the child signals (it terminates the session directly when no agent row exists yet). `agent subscribe --device` records a cross-device watch: the current terminal receives the same blocked/done/exited notification lines for the remote child, delivered by this machine's daemon and naming the device (`[spaces] <session> on <device-id> is done`). A `--device` naming this machine is validated like a local watch (self-edges and subscription cycles are rejected); cross-device cycles to a remote device cannot be detected (the remote's own subscriptions are not queryable locally).
            """, version: AppVersion.current,
        subcommands: [
            ProjectCommand.self, WorkspaceCommand.self, AgentCommand.self, TerminalCommand.self, DeviceCommand.self, DaemonCommand.self,
            MCPCommand.self,
        ])

    public init() {}
}

struct ProjectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "project", abstract: "Manage Spaces projects.", subcommands: [ProjectListCommand.self, ProjectCreateCommand.self])
}

/// Renders one project as a tab-separated row. Shared by the local and `--device` paths so both forms
/// print identical columns; the two overloads adapt the local profile summary and the device overview
/// summary to the same primitives.
func projectListRow(id: String, name: String, dir: String) -> String { "\(id)\tname=\(name)\tdir=\(dir)" }
func projectListRow(_ summary: TerminalServiceProfileProjectSummary) -> String {
    projectListRow(id: summary.id, name: summary.name, dir: summary.dir)
}
func projectListRow(_ summary: SpacesDeviceProjectSummary) -> String { projectListRow(id: summary.id, name: summary.name, dir: summary.dir) }

/// Renders one workspace as a tab-separated row. Shared by the local and `--device` paths; the device
/// overview carries every column the local record surfaces here (id, project, branch, run state, name).
func workspaceListRow(id: String, projectID: String, branch: String?, isRunning: Bool, displayName: String) -> String {
    "\(id)\tproject=\(projectID)\tbranch=\(branch ?? "-")\trunning=\(isRunning)\tname=\(displayName)"
}
func workspaceListRow(_ record: TerminalServiceProfileWorkspaceRecord) -> String {
    workspaceListRow(id: record.id, projectID: record.projectID, branch: record.branch, isRunning: record.isRunning, displayName: record.displayName)
}
func workspaceListRow(_ summary: SpacesDeviceWorkspaceSummary) -> String {
    workspaceListRow(
        id: summary.id, projectID: summary.projectID, branch: summary.branch, isRunning: summary.isRunning, displayName: summary.displayName)
}

struct ProjectListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List projects on this or a paired device.")

    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local projects.") var device: String?

    func run() throws {
        let context = CLIContext()
        if let record = try SpacesPairedDeviceSelection.target(device) {
            let projects = try SpacesDeviceClient.projects(context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            context.output.emitLines(projects.map(projectListRow))
            return
        }
        let projects = try TerminalService.sendProfileCommand(.projectList).projects ?? []
        context.output.emitLines(projects.map(projectListRow))
    }
}

struct ProjectCreateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create", abstract: "Create a project from a folder or a git URL on this or a paired device.")

    @Option(
        name: .long,
        help:
            "Folder to register: the root of a repository's main checkout, or any folder outside git. With --device, an absolute or ~ path on that device."
    ) var dir: String?
    @Option(name: .customLong("git-url"), help: "Git repository URL for the daemon to clone.") var gitURL: String?
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine.") var device: String?

    func validate() throws {
        guard (normalizedNonEmpty(dir) == nil) != (normalizedNonEmpty(gitURL) == nil) else {
            throw ValidationError("Provide exactly one of --dir or --git-url.")
        }
        // This machine's own id runs here (see `SpacesPairedDeviceSelection.target`), where the shell resolves the path.
        if let device, device.trimmingCharacters(in: .whitespacesAndNewlines) != (try? SpacesDevicePairingClient.localPairedDeviceID()),
            let dir = normalizedNonEmpty(dir), !isDaemonResolvableProjectDirectory(dir)
        {
            throw ValidationError("--dir must be an absolute path or start with ~ when used with --device: the device resolves it, not this shell.")
        }
    }

    func run() throws {
        let context = CLIContext()
        let record = try SpacesPairedDeviceSelection.target(device)
        let source: TerminalServiceProjectCreateSource
        if let dir = normalizedNonEmpty(dir) {
            source = .dir(record == nil ? localProjectDirectory(dir, currentDirectory: context.currentDirectoryPath()) : dir)
        } else if let gitURL = normalizedNonEmpty(gitURL) {
            source = .gitURL(gitURL)
        } else {
            throw ValidationError("Provide exactly one of --dir or --git-url.")
        }
        let report = try createProject(source, device: record)
        context.output.emit(report.row)
    }
}

/// The deadline the CLI gives a profile command whose daemon work is real work rather than a database
/// round trip: workspace start (setup plus process launches), stop and restart (a stop script, plus waiting
/// for terminal sessions to exit), and terminal stop (waiting for one session to exit, and for an automation
/// session, for its run to cancel). `sendProfileCommand`'s default budget covers the round trip alone, so a
/// command still doing that work would be reported as a timeout. The value is the deadline the Device API
/// gives the same daemon operations, so one operation cannot end up with two deadlines that drift apart.
private let longRunningProfileCommandTimeout = SpacesDeviceAPICommand.longRunningMutationTimeoutSeconds

struct WorkspaceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "workspace", abstract: "Manage Spaces workspaces.",
        subcommands: [
            WorkspaceListCommand.self, WorkspaceCreateCommand.self, WorkspaceStartCommand.self, WorkspaceStopCommand.self,
            WorkspaceRestartCommand.self,
        ])
}

struct WorkspaceListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List workspaces on this or a paired device.")

    @Option(name: .long, help: "Project ID. When omitted, lists workspaces from every project.") var project: String?
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local workspaces.") var device: String?

    func run() throws {
        let context = CLIContext()
        if let record = try SpacesPairedDeviceSelection.target(device) {
            var workspaces = try SpacesDeviceClient.workspaces(context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            if let project { workspaces = workspaces.filter { $0.projectID == project } }
            context.output.emitLines(workspaces.map(workspaceListRow))
            return
        }
        let workspaces = try TerminalService.sendProfileCommand(.workspaceList(.init(projectID: project))).workspaces ?? []
        context.output.emitLines(workspaces.map(workspaceListRow))
    }
}

struct WorkspaceCreateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "create", abstract: "Create a workspace on this or a paired device.")

    @Option(name: .long, help: "Project ID.") var project: String
    @Option(name: .long, help: "Workspace branch.") var branch: String
    @Option(name: .long, help: "Base branch for new branch creation.") var baseBranch: String?
    @Flag(name: .long, help: "Use an existing branch instead of creating a new branch.") var existingBranch = false
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine.") var device: String?

    func run() throws {
        let context = CLIContext()
        if let record = try SpacesPairedDeviceSelection.target(device) {
            // The remote path runs the workspace's setup script in the background, so the response
            // returns before setup completes; the message reports the created workspace by name.
            let response = try SpacesDeviceClient.createWorkspace(
                projectID: project, branch: branch, baseBranch: baseBranch, allowExistingBranchReuse: existingBranch,
                context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            context.output.emit(response.message)
            return
        }
        let workspace = try requireProfileWorkspace(
            try TerminalService.sendProfileCommand(
                .workspaceCreate(.init(projectID: project, branch: branch, baseBranch: baseBranch, existingBranch: existingBranch))))
        context.output.emit("Created workspace \(workspace.id)\tproject=\(workspace.projectID)\tbranch=\(workspace.branch ?? "-")")
    }
}

struct WorkspaceStartCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "start", abstract: "Ensure a workspace is running on this or a paired device.")

    @Option(name: .long, help: "Workspace ID. Defaults to the workspace containing the current directory.") var workspace: String?
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine.") var device: String?

    func run() throws {
        let context = CLIContext()
        if let record = try SpacesPairedDeviceSelection.target(device) {
            let workspace = try requiredRemoteWorkspaceID(workspace)
            let response = try SpacesDeviceClient.launchWorkspace(
                workspaceID: workspace, context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            context.output.emit(response.message)
            if let notice = response.mutationNotice, !notice.isEmpty { context.output.emit(notice) }
            return
        }
        let payload = TerminalServiceWorkspaceLifecyclePayload(cwd: context.currentDirectoryPath(), workspaceID: workspace)
        let response = try TerminalService.sendProfileCommand(.workspaceStart(payload), timeout: longRunningProfileCommandTimeout)
        let resolved = try requireProfileWorkspace(response)
        context.output.emit("Workspace is running \(resolved.id)")
        if let notice = response.notice, !notice.isEmpty { context.output.emit(notice) }
    }
}

struct WorkspaceStopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "stop", abstract: "Stop a workspace on this or a paired device.")

    @Option(name: .long, help: "Workspace ID. Defaults to the workspace containing the current directory.") var workspace: String?
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine.") var device: String?

    func run() throws {
        let context = CLIContext()
        if let record = try SpacesPairedDeviceSelection.target(device) {
            let workspace = try requiredRemoteWorkspaceID(workspace)
            let response = try SpacesDeviceClient.stopWorkspace(
                workspaceID: workspace, context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            context.output.emit(response.message)
            return
        }
        let payload = TerminalServiceWorkspaceLifecyclePayload(cwd: context.currentDirectoryPath(), workspaceID: workspace)
        let resolved = try requireProfileWorkspace(
            try TerminalService.sendProfileCommand(.workspaceStop(payload), timeout: longRunningProfileCommandTimeout))
        context.output.emit("Workspace stopped \(resolved.id)")
    }
}

struct WorkspaceRestartCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restart",
        abstract: "Relaunch a workspace's configured processes on this or a paired device. Leaves ad hoc terminals and coding agents running.")

    @Option(name: .long, help: "Workspace ID. Defaults to the workspace containing the current directory.") var workspace: String?
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine.") var device: String?

    func run() throws {
        let context = CLIContext()
        if let record = try SpacesPairedDeviceSelection.target(device) {
            let workspace = try requiredRemoteWorkspaceID(workspace)
            let response = try SpacesDeviceClient.restartWorkspace(
                workspaceID: workspace, context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            context.output.emit(response.message)
            if let notice = response.mutationNotice, !notice.isEmpty { context.output.emit(notice) }
            return
        }
        let payload = TerminalServiceWorkspaceLifecyclePayload(cwd: context.currentDirectoryPath(), workspaceID: workspace)
        let response = try TerminalService.sendProfileCommand(.workspaceRestart(payload), timeout: longRunningProfileCommandTimeout)
        let resolved = try requireProfileWorkspace(response)
        context.output.emit("Workspace restarted \(resolved.id)")
        if let notice = response.notice, !notice.isEmpty { context.output.emit(notice) }
    }
}

func requiredRemoteWorkspaceID(_ workspaceID: String?) throws -> String {
    guard let workspaceID = normalizedNonEmpty(workspaceID) else {
        throw ValidationError(
            "--workspace is required with --device: a remote workspace cannot infer the workspace from the current directory. Pass --workspace <id>.")
    }
    return workspaceID
}

struct AgentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent", abstract: "Manage and orchestrate coding-agent sessions.",
        subcommands: [
            AgentSignalCommand.self, AgentListCommand.self, AgentStatusCommand.self, AgentBriefCommand.self, AgentSpawnCommand.self,
            AgentKillCommand.self, AgentSubscribeCommand.self, AgentUnsubscribeCommand.self, AgentStatuslineCommand.self,
        ])
}

/// Renders one agent session as a tab-separated `key=value` row, matching the terminal-list convention.
/// The leading column is the terminal session id (the target for `terminal send`, subscriptions, and the
/// `open` deep link); missing optional values render as `-`. `deviceID`, when present, qualifies the
/// `open` deep link so it points at the agent on its paired device (`?device=<id>`). `signaled=`
/// reports whether the agent has emitted at least one lifecycle hook signal (`lastSignalAt` is set) —
/// informational hook-health, distinct from spawn's input-readiness gate. `brief=` is the brief's one-line
/// headline, never the document, so the row stays one line; `agent brief read` prints the document.
func agentSessionRow(
    terminalSessionID: String, agent: String?, status: String, signaled: Bool, briefSummary: String?, briefUpdatedAt: String?, projectName: String,
    workspaceName: String, branch: String?, deviceID: String? = nil
) -> String {
    [
        terminalSessionID, "agent=\(agent ?? "-")", "status=\(status)", "signaled=\(signaled)", "brief=\(briefSummary ?? "-")",
        "briefUpdatedAt=\(briefUpdatedAt ?? "-")", "project=\(projectName)", "workspace=\(workspaceName)", "branch=\(branch ?? "-")",
        "open=\(SpacesTerminalDeepLink(sessionID: terminalSessionID, deviceID: deviceID).absoluteString)",
    ].joined(separator: "\t")
}

func agentSessionRow(_ row: TerminalServiceAgentSessionRow) -> String {
    agentSessionRow(
        terminalSessionID: row.terminalSessionID ?? row.id, agent: row.agent, status: row.status, signaled: row.lastSignalAt != nil,
        briefSummary: row.briefSummary, briefUpdatedAt: row.briefUpdatedAt, projectName: row.projectName, workspaceName: row.workspaceName,
        branch: row.branch)
}

/// Renders a paired-device agent row, qualifying the `open` deep link with the device record id so a
/// click resolves the session on its owning device.
func agentSessionRow(_ row: SpacesDeviceAgentSessionRow, deviceID: String) -> String {
    agentSessionRow(
        terminalSessionID: row.terminalSessionID ?? row.id, agent: row.agent, status: row.status, signaled: row.lastSignalAt != nil,
        briefSummary: row.briefSummary, briefUpdatedAt: row.briefUpdatedAt, projectName: row.projectName, workspaceName: row.workspaceName,
        branch: row.branch, deviceID: deviceID)
}

/// Resolves the terminal session id to act on for `status`/`brief`, defaulting to the current Spaces
/// terminal's `SPACES_TERMINAL_TRACKING_ID`. Unlike `agent signal`, these commands always target a
/// specific session, so a missing id is an error rather than a silent no-op.
func resolvedAgentSessionID(_ session: String?, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
    if let session = session?.trimmingCharacters(in: .whitespacesAndNewlines), !session.isEmpty { return session }
    let envValue = environment[WorkspaceOrchestrator.terminalTrackingIDEnvVar]?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let envValue, !envValue.isEmpty { return envValue }
    throw ValidationError("--session is required, or run inside a Spaces terminal so \(WorkspaceOrchestrator.terminalTrackingIDEnvVar) is set.")
}

/// The pid to send with a request to this host's daemon whose terminal defaulted from the environment:
/// this process, because it is the one whose place in the terminal's process tree the daemon checks.
/// nil when `explicit` names the terminal, since an explicit target states intent and is not checked.
///
/// Never send it to a paired device: the id would name a terminal on this host, and the pid a process on
/// this host.
func environmentCallerProcessID(explicit: String?, processID: Int32 = getpid()) -> Int32? {
    explicit?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? nil : processID
}

struct AgentListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List coding-agent sessions on this or a paired device.")

    @Option(name: .long, help: "Workspace ID. When omitted, lists agents across every workspace.") var workspace: String?
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local sessions.") var device: String?
    @Flag(name: .long, help: "Emit machine-readable JSON.") var json = false

    func run() throws {
        let context = CLIContext()
        if let record = try SpacesPairedDeviceSelection.target(device) {
            let rows = try SpacesDeviceClient.listAgentSessions(
                workspaceID: workspace, context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            if json {
                try context.output.emitJSON(rows.map { AgentSessionRowJSON($0, deviceID: record.id) })
                return
            }
            if rows.isEmpty {
                context.output.emit("No agent sessions.")
                return
            }
            context.output.emitLines(rows.map { agentSessionRow($0, deviceID: record.id) })
            return
        }
        let rows = try TerminalService.sendProfileCommand(.agentList(.init(workspaceID: workspace))).agentSessions ?? []
        if json {
            try context.output.emitJSON(rows.map { AgentSessionRowJSON($0) })
            return
        }
        if rows.isEmpty {
            context.output.emit("No agent sessions.")
            return
        }
        context.output.emitLines(rows.map(agentSessionRow))
    }
}

struct AgentStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Show a single coding-agent session's status.")

    @Option(name: .long, help: "Spaces terminal session ID. Defaults to SPACES_TERMINAL_TRACKING_ID.") var session: String?
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local sessions.") var device: String?
    @Flag(name: .long, help: "Emit machine-readable JSON.") var json = false

    func run() throws {
        let context = CLIContext()
        if let record = try SpacesPairedDeviceSelection.target(device) {
            let sessionID = try resolvedAgentSessionID(session)
            guard
                let row = try SpacesDeviceClient.listAgentSessions(
                    sessionID: sessionID, context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp())
                ).first
            else { throw ValidationError("No agent session for terminal \(sessionID) on \(record.name).") }
            if json {
                try context.output.emitJSON(AgentSessionRowJSON(row, deviceID: record.id))
                return
            }
            context.output.emit(agentSessionRow(row, deviceID: record.id))
            return
        }
        let sessionID = try resolvedAgentSessionID(session)
        guard
            let row =
                (try TerminalService.sendProfileCommand(
                    .agentList(.init(sessionID: sessionID, callerProcessID: environmentCallerProcessID(explicit: session)))
                ).agentSessions ?? []).first
        else { throw ValidationError("No agent session for terminal \(sessionID).") }
        if json {
            try context.output.emitJSON(AgentSessionRowJSON(row))
            return
        }
        context.output.emit(agentSessionRow(row))
    }
}

struct AgentBriefCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "brief", abstract: "Write, read, or clear a coding agent's brief, the markdown status page Spaces shows beside its terminal.",
        subcommands: [AgentBriefWriteCommand.self, AgentBriefReadCommand.self, AgentBriefClearCommand.self])
}

struct AgentBriefWriteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "write", abstract: "Replace a coding agent's brief with a markdown document (an empty one clears it).")

    // A markdown argument that starts with `-` (a list-first brief) parses as an option, so the help names
    // the two spellings that pass it through: `--` before it, or the document on standard input.
    @Argument(help: "The brief as markdown. Read from standard input when omitted. Put -- before markdown that starts with -.") var markdown: String?
    @Option(name: .long, help: "Spaces terminal session ID. Defaults to SPACES_TERMINAL_TRACKING_ID.") var session: String?
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local sessions.") var device: String?

    /// Prints the daemon's message on both paths rather than a fixed confirmation: the daemon words the
    /// outcome (`WorkspaceOrchestrator.agentBriefWriteMessage`), so markdown that sanitizes to nothing
    /// reports the clear it caused instead of claiming a write.
    func run() throws {
        let context = CLIContext()
        let sessionID = try resolvedAgentSessionID(session)
        let markdown = resolvedMarkdown(standardInput: .standardInput)
        if let record = try SpacesPairedDeviceSelection.target(device) {
            let response = try SpacesDeviceClient.writeAgentBrief(
                sessionID: sessionID, markdown: markdown, context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            context.output.emit(response.message)
            return
        }
        let response = try TerminalService.sendProfileCommand(
            .agentBriefWrite(.init(sessionID: sessionID, markdown: markdown, callerProcessID: environmentCallerProcessID(explicit: session))))
        context.output.emit(response.message)
    }

    /// The document to write: the positional argument when given, else everything on `standardInput`, so
    /// an agent can pipe a multi-line document in without shell-quoting it.
    func resolvedMarkdown(standardInput: FileHandle) -> String {
        if let markdown { return markdown }
        return String(decoding: standardInput.readDataToEndOfFile(), as: UTF8.self)
    }
}

struct AgentBriefReadCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "read", abstract: "Print a coding agent's brief as markdown. Exits 1 when the agent has no brief.")

    @Option(name: .long, help: "Spaces terminal session ID. Defaults to SPACES_TERMINAL_TRACKING_ID.") var session: String?
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local sessions.") var device: String?

    func run() throws {
        let context = CLIContext()
        let sessionID = try resolvedAgentSessionID(session)
        let brief: String?
        if let record = try SpacesPairedDeviceSelection.target(device) {
            brief = try SpacesDeviceClient.readAgentBrief(
                sessionID: sessionID, context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp())
            ).brief
        } else {
            brief = try TerminalService.sendProfileCommand(
                .agentBriefRead(.init(sessionID: sessionID, callerProcessID: environmentCallerProcessID(explicit: session)))
            ).agentBrief?.brief
        }
        // No brief is an answer, not a failure of the command, but it exits 1 so a script can tell "nothing
        // to read" apart from an empty document, and the notice goes to stderr so stdout only ever carries
        // markdown.
        guard let brief else {
            context.output.emitError("No brief for terminal \(sessionID).")
            throw ExitCode.failure
        }
        context.output.emit(brief)
    }
}

struct AgentBriefClearCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "clear", abstract: "Clear a coding agent's brief.")

    @Option(name: .long, help: "Spaces terminal session ID. Defaults to SPACES_TERMINAL_TRACKING_ID.") var session: String?
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local sessions.") var device: String?

    func run() throws {
        let context = CLIContext()
        let sessionID = try resolvedAgentSessionID(session)
        if let record = try SpacesPairedDeviceSelection.target(device) {
            try SpacesDeviceClient.clearAgentBrief(
                sessionID: sessionID, context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            context.output.emit(WorkspaceOrchestrator.agentBriefClearedMessage)
            return
        }
        let response = try TerminalService.sendProfileCommand(
            .agentBriefClear(.init(sessionID: sessionID, callerProcessID: environmentCallerProcessID(explicit: session))))
        context.output.emit(response.message)
    }
}

/// Raised when a spawned agent never becomes ready for input within the readiness budget — either the
/// daemon's foreground classifier never identified a coding agent, or the identified agent's TUI never
/// took the terminal over (a trust/auth gate holding it, or a start that stalled). The session is left
/// running for inspection.
struct AgentSpawnReadinessTimeoutError: LocalizedError {
    let sessionID: String
    let command: String
    let timeoutSeconds: Int

    var errorDescription: String? {
        "Agent session \(sessionID) was not ready to receive input within \(timeoutSeconds)s (`\(command)` was never identified as a running coding agent, or its interface never started reading input). The session is left running; inspect with: spaces terminal tail \(sessionID)"
    }
}

/// Raised when a spawned agent's child ends before it is ever identified as a running coding agent — the
/// command did not run (an unresolvable binary, an immediately rejected argument, a crash on start).
///
/// The child's exit is the cause and is reported as such, along with the last lines it wrote, which is
/// where the shell's own diagnosis lands (`zsh:1: command not found: claude`). Blaming foreground
/// classification here would point the reader at the classifier for a command that never ran.
/// `deviceName` is nil for a local spawn and the paired device's name for a remote one, which qualifies
/// the inspect hint so it names the device the session lives on.
struct AgentSpawnChildExitedError: LocalizedError {
    let sessionID: String
    let command: String
    let state: TerminalSessionState
    let lastOutputLines: [String]
    let deviceName: String?

    var errorDescription: String? {
        let output = lastOutputLines.isEmpty ? "It produced no output." : "Last output: \(lastOutputLines.joined(separator: " / "))."
        let deviceSuffix = deviceName.map { " --device \(shellQuotedArgument($0))" } ?? ""
        return
            "Agent session \(sessionID) \(state.rawValue) before it was detected as a running coding agent: `\(command)` did not stay running. \(output) Inspect with: spaces terminal tail \(sessionID)\(deviceSuffix)"
    }
}

/// Single-quotes a value for use as one shell argument in a pasteable command hint (e.g. the `--device`
/// selector above). No shell-quoting helper is reachable from this target: the existing ones
/// (`AgentHookCommand.shellQuoted` in `spacesterminalcore`, `Orchestrator.shellQuoted` in `workspacecore`)
/// are non-public or instance-scoped, so this is a small local copy of the same escaping rule rather than
/// a cross-module dependency for one call site.
private func shellQuotedArgument(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// Result of a `spaces agent spawn`: the terminal session the daemon started and which coding agent
/// foreground detection identified. `deviceID` is nil for a local spawn and the paired device's id for a
/// remote one (it qualifies the `open` deep link). `agent list`/`status` (keyed on `terminalSessionID`)
/// surface the agent's live status once it reports one — the agent row may not exist yet at spawn return
/// (rows appear on the first hook signal), which is also why `subscribed` can be false.
///
/// `open` is computed once here (mirroring `AgentSessionRowJSON`), so the text row (`agentSpawnResultLine`,
/// which reads `result.open`), `--json`, and the MCP `spaces_agent_spawn` tool (which forwards it onto
/// `TerminalServiceAgentSpawnResult.open`) can never disagree on the rendered deep link.
struct AgentSpawnResult: Codable, Equatable {
    let terminalSessionID: String
    let workspaceID: String?
    let detectedAgent: String
    /// nil for a local spawn; the paired device's id for a remote one.
    let deviceID: String?
    /// False when the child had no agent row yet at spawn return (rows appear on the first hook
    /// signal), so no watch edge was recorded; the caller subscribes explicitly once the agent signals.
    let subscribed: Bool
    /// Rendered `spaces://terminal/<session-id>` deep link, device-qualified when `deviceID` is set —
    /// exactly what the text row's `open=` column prints.
    let open: String

    init(terminalSessionID: String, workspaceID: String?, detectedAgent: String, deviceID: String?, subscribed: Bool) {
        self.terminalSessionID = terminalSessionID
        self.workspaceID = workspaceID
        self.detectedAgent = detectedAgent
        self.deviceID = deviceID
        self.subscribed = subscribed
        self.open = SpacesTerminalDeepLink(sessionID: terminalSessionID, deviceID: deviceID).absoluteString
    }
}

/// Spawns a coding agent on this machine and blocks until the daemon identifies its foreground kind and
/// its TUI keeps bracketed paste enabled for the input-readiness confirmation (readiness is not a hook
/// signal). It delivers no prompt: spawn returns when the agent is ready for input, and the orchestrator
/// sends the prompt with `terminal send text --submit` and confirms work with `terminal tail`/`agent status`.
/// A child that ends before it is identified fails
/// the spawn at that moment, reporting its exit and last output. Auto-subscribes the spawning terminal
/// when the child already has an agent row. Shared by `agent spawn` and the `spaces_agent_spawn` MCP
/// tool so both block identically.
func performAgentSpawn(
    cwd: String, workspace: String?, command: String, title: String?, timeoutSeconds: Int, subscriberSessionID: String?,
    automationRunID: String? = nil, pollInterval: TimeInterval = 0.5
) throws -> AgentSpawnResult {
    // The subscriber and the automation run id both come from the environment, so the daemon checks this
    // process against them before the child is started rather than after the subscription is refused.
    let callerProcessID = environmentCallerProcessID(explicit: nil)
    let spawnResponse = try TerminalService.sendProfileCommand(
        .agentSpawn(
            .init(
                cwd: cwd, workspaceID: workspace, command: command, title: title, automationRunID: automationRunID,
                callerProcessID: subscriberSessionID != nil || automationRunID != nil ? callerProcessID : nil,
                callerTerminalSessionID: subscriberSessionID)), timeout: TerminalService.createSessionRequestTimeout())
    guard let session = spawnResponse.terminalSession else {
        throw WorkspaceError.invalidArgument(message: "spacesd did not return an agent session.")
    }
    let childSessionID = session.id
    let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))

    // Readiness requires the daemon's foreground classification and a stable bracketed-paste interval from
    // the agent TUI. It does not wait for a hook signal (a promptless Codex never emits one), and the agent
    // orchestration row may not exist yet at this point. A child that ends first ends the wait immediately
    // with its own exit as the cause.
    let detected: TerminalDetectedAgentKind
    switch try AgentSpawnReadiness.awaitReadiness(
        deadline: deadline, pollInterval: pollInterval, snapshot: { try spawnedSessionSnapshot(childSessionID: childSessionID) })
    {
    case .ready(let kind): detected = kind
    case .ended(let state):
        throw AgentSpawnChildExitedError(
            sessionID: childSessionID, command: command, state: state, lastOutputLines: lastSpawnedSessionOutputLines(childSessionID: childSessionID),
            deviceName: nil)
    case .timedOut: throw AgentSpawnReadinessTimeoutError(sessionID: childSessionID, command: command, timeoutSeconds: timeoutSeconds)
    }

    // Auto-subscribe the spawning terminal, but only when the child already has an agent row: rows
    // appear on the first hook signal, and a spawned `.agent` session has none at detection time. No
    // row → skip cleanly (there is nothing to key the subscription on yet).
    var subscribed = false
    if let subscriberSessionID, subscriberSessionID != childSessionID,
        let rowID = try resolvedAgentRowIDIfPresent(forChildTerminalSessionID: childSessionID)
    {
        _ = try TerminalService.sendProfileCommand(
            .agentSubscribe(.init(subscriberTerminalSessionID: subscriberSessionID, agentSessionID: rowID, callerProcessID: callerProcessID)),
            timeout: 5)
        subscribed = true
    }

    return AgentSpawnResult(
        terminalSessionID: childSessionID, workspaceID: session.launchConfiguration?.workspaceID, detectedAgent: detected.displayLabel, deviceID: nil,
        subscribed: subscribed)
}

/// One readiness poll of a locally spawned session, read from the session's runtime state — the record
/// the daemon writes for it, carrying both the foreground classification and the run state.
///
/// It is read directly rather than through `.terminalList`, which lists only live interactive sessions:
/// a child that died is exactly the case spawn has to detect, and it drops out of that listing instead of
/// reporting that it ended.
///
/// A `terminal_runtime_states` row that does not exist yet reads as no snapshot rather than a thrown
/// error: the daemon's session-start response can return before that row's write commits, since the two
/// are not ordered against each other, so the very first poll can race an absent row for an agent that is
/// in fact starting up fine. Throwing there would abort the spawn on nothing but a timing accident —
/// exactly the failure class fail-fast-on-child-exit was added to fix. This matches
/// `remoteSpawnedSessionSnapshot`, which already returns a no-state snapshot for a session the device
/// overview does not carry yet. Do not "harden" this back into an unconditional throw; only the specific
/// unknown-session case is swallowed, and any other read failure still propagates — see `snapshotOrPending`.
private func spawnedSessionSnapshot(childSessionID: String) throws -> AgentSpawnReadiness.SessionSnapshot {
    try snapshotOrPending {
        let runtimeState = try TerminalSessionPersistence.readRuntimeState(paths: try TerminalSessionPaths.forSession(id: childSessionID))
        return .init(
            detectedKind: runtimeState.foregroundDetectedAgentKind, bracketedPasteActive: runtimeState.bracketedPasteActive, state: runtimeState.state
        )
    }
}

/// Runs one runtime-state `read`, treating an absent row (`TerminalSessionPersistenceError.unknownSession`)
/// as "nothing to report yet" instead of a failure, so a poll racing the row's write keeps going rather
/// than aborting the spawn. Any other error propagates unchanged: a genuinely broken read (a corrupt
/// profile database, for instance) must still fail loudly rather than being swallowed into an infinite
/// poll. Factored out of `spawnedSessionSnapshot` so this catching policy is directly testable with an
/// injected `read` closure, the same way `AgentSpawnReadiness.awaitReadiness` takes an injected `snapshot`.
func snapshotOrPending(catching read: () throws -> AgentSpawnReadiness.SessionSnapshot) throws -> AgentSpawnReadiness.SessionSnapshot {
    do { return try read() } catch TerminalSessionPersistenceError.unknownSession {
        return .init(detectedKind: nil, bracketedPasteActive: false, state: nil)
    }
}

/// The last lines a spawned session wrote, for the failure message. Best effort: a child that died
/// before writing anything has no output to read, and its exit is still the error worth reporting.
private func lastSpawnedSessionOutputLines(childSessionID: String) -> [String] {
    guard
        let tail = try? TerminalService.sendProfileCommand(.terminalTail(.init(sessionID: childSessionID, lineCount: 20)), timeout: 5).terminalOutput
    else { return [] }
    return AgentSpawnReadiness.lastNonBlankLines(inTail: tail)
}

/// One readiness poll of a session spawned on a paired device, read from the device overview's terminal
/// session summary (`SpacesDeviceClient.terminalSessions`). This is the remote analogue of
/// `spawnedSessionSnapshot`: the summary carries the daemon's live foreground detection and run state
/// over the wire, so a spawned-but-unsignaled remote session reports its detected kind even though no
/// agent-orchestration row exists yet. The detected-kind wire field is the kind's raw value; an
/// unrecognized value maps to nil so the poll keeps going. A session the overview does not carry reports
/// no state, which also leaves the poll running.
private func remoteSpawnedSessionSnapshot(childSessionID: String, context: DeviceRequestContext) throws -> AgentSpawnReadiness.SessionSnapshot {
    let summaries = try SpacesDeviceClient.terminalSessions(context: context)
    guard let summary = summaries.first(where: { $0.id == childSessionID }) else {
        return .init(detectedKind: nil, bracketedPasteActive: false, state: nil)
    }
    return .init(
        detectedKind: summary.foregroundDetectedAgentKind.flatMap(TerminalDetectedAgentKind.init(rawValue:)),
        bracketedPasteActive: summary.bracketedPasteActive, state: summary.state)
}

/// The last lines a session spawned on a paired device wrote, for the failure message. Best effort for
/// the same reason as `lastSpawnedSessionOutputLines`.
private func lastRemoteSpawnedSessionOutputLines(childSessionID: String, context: DeviceRequestContext) -> [String] {
    guard let tail = try? SpacesDeviceClient.tailTerminalOutput(sessionID: childSessionID, lines: 20, context: context) else { return [] }
    return AgentSpawnReadiness.lastNonBlankLines(inTail: tail)
}

/// The agent-session row id bound to a child terminal session, or nil when none exists yet (the child
/// has not reported a hook signal). Unlike `resolvedAgentRowID`, a missing row is not an error: spawn's
/// auto-subscribe skips cleanly when the row has not appeared.
private func resolvedAgentRowIDIfPresent(forChildTerminalSessionID childSessionID: String) throws -> String? {
    try TerminalService.sendProfileCommand(.agentList(.init(sessionID: childSessionID)), timeout: 5).agentSessions?.first?.id
}

/// Spawns a coding agent on a paired device and blocks until the device's foreground classifier
/// identifies its foreground kind and its TUI maintains bracketed paste through the input confirmation,
/// matching the local readiness gate.
/// The Device API carries both runtime facts over the wire on the terminal session summary, read from the
/// device overview, so a remote client polls readiness and the child's run state just as the local CLI
/// polls the session's own runtime state — including the fail-fast on a child that ends first. Detection is read from
/// the terminal summary, not `listAgentSessions`, because the spawned `.agent` session has no
/// agent-orchestration row until its first hook signal (a promptless Codex never signals). It delivers
/// no prompt: the orchestrator sends the prompt through the device terminal-input path and confirms work
/// itself. Auto-subscribes the spawning terminal to the remote child as a cross-device watch edge, but
/// only once the child has an agent row on the device (cross-device subscribe validates against the
/// remote agent listing, which is empty until the first hook signal) — no row → skip cleanly, matching
/// local. Returns the spawn result carrying the device id so the `open` deep link is device-qualified.
///
/// Automation-run attribution is deliberately NOT forwarded here: an `SPACES_AUTOMATION_RUN_ID` names a run
/// row that exists only in the local daemon's database, so stamping it on a session the remote daemon owns
/// would leave a dangling reference the remote's sweep/prune/end-agents can never match. Only local spawns
/// carry the run id (see `performAgentSpawn`).
func performRemoteAgentSpawn(
    device: SpacesPairedDeviceRecord, workspace: String, command: String, title: String?, timeoutSeconds: Int, subscriberSessionID: String?,
    pollInterval: TimeInterval = 0.5
) throws -> AgentSpawnResult {
    // Every SpacesDeviceClient call below targets this same device/clientApp pair, so it is resolved
    // once here and reused rather than rebuilt at each call site.
    let context = DeviceRequestContext(device: device, clientApp: cliDeviceClientApp())
    // The subscription is recorded on the local daemon, which refuses a caller outside the subscriber's
    // terminal. That refusal would come only after the remote child is running, and a retry would start
    // another child, so the local daemon checks the caller first. A list of the subscriber's own agents is
    // a read the same caller gate covers.
    if let subscriberSessionID {
        _ = try TerminalService.sendProfileCommand(
            .agentList(.init(sessionID: subscriberSessionID, callerProcessID: environmentCallerProcessID(explicit: nil))), timeout: 30)
    }
    let spawnResponse = try SpacesDeviceClient.spawnAgentSession(workspaceID: workspace, command: command, title: title, context: context)
    guard let childSessionID = spawnResponse.sessionID else {
        throw WorkspaceError.invalidArgument(message: "\(device.name) did not return an agent session.")
    }
    let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))

    let detected: TerminalDetectedAgentKind
    switch try AgentSpawnReadiness.awaitReadiness(
        deadline: deadline, pollInterval: pollInterval,
        snapshot: { try remoteSpawnedSessionSnapshot(childSessionID: childSessionID, context: context) })
    {
    case .ready(let kind): detected = kind
    case .ended(let state):
        throw AgentSpawnChildExitedError(
            sessionID: childSessionID, command: command, state: state,
            lastOutputLines: lastRemoteSpawnedSessionOutputLines(childSessionID: childSessionID, context: context), deviceName: device.name)
    case .timedOut: throw AgentSpawnRemoteReadinessTimeoutError(sessionID: childSessionID, command: command, timeoutSeconds: timeoutSeconds)
    }

    var subscribed = false
    if let subscriberSessionID, subscriberSessionID != childSessionID,
        try SpacesDeviceClient.listAgentSessions(sessionID: childSessionID, context: context).contains(where: {
            $0.terminalSessionID == childSessionID
        })
    {
        // The cross-device watch edge is recorded on the local daemon (which owns this terminal); it
        // keys on the child's terminal session id and names the device the child lives on.
        _ = try TerminalService.sendProfileCommand(
            .agentSubscribe(
                .init(
                    subscriberTerminalSessionID: subscriberSessionID, agentSessionID: childSessionID, deviceID: device.id,
                    callerProcessID: environmentCallerProcessID(explicit: nil))), timeout: 30)
        subscribed = true
    }

    return AgentSpawnResult(
        terminalSessionID: childSessionID, workspaceID: workspace, detectedAgent: detected.displayLabel, deviceID: device.id, subscribed: subscribed)
}

/// Raised when a remote spawned agent never becomes ready for input within the readiness budget. The
/// device reports the same two readiness facts as a local session, so the remote wait ends for the same
/// reasons as `AgentSpawnReadinessTimeoutError`; the session is left running on the device for inspection.
struct AgentSpawnRemoteReadinessTimeoutError: LocalizedError {
    let sessionID: String
    let command: String
    let timeoutSeconds: Int

    var errorDescription: String? {
        "Remote agent session \(sessionID) was not ready to receive input within \(timeoutSeconds)s (`\(command)` was never identified as a running coding agent, or its interface never started reading input). The session is left running; inspect with: spaces terminal tail \(sessionID) --device <name>"
    }
}

/// Resolves the agent-session row id watched by a subscription, given the child's terminal session id.
/// Subscriptions target the agent **row** id, but users address the child by its terminal session id,
/// so this bridges the two through the daemon's agent listing. Errors loudly when the child has no
/// agent row (it has not signaled its hooks yet).
func resolvedAgentRowID(forChildTerminalSessionID childSessionID: String) throws -> String {
    let rows = try TerminalService.sendProfileCommand(.agentList(.init(sessionID: childSessionID)), timeout: 5).agentSessions ?? []
    guard let row = rows.first else {
        throw ValidationError(
            "No agent session for terminal \(childSessionID). The child must have reported a lifecycle signal before it can be watched.")
    }
    return row.id
}

/// Resolves the subscriber terminal session id for `agent subscribe`/`unsubscribe`, defaulting to the
/// current Spaces terminal's `SPACES_TERMINAL_TRACKING_ID`. Errors when neither is available.
func resolvedSubscriberSessionID(_ subscriber: String?, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String {
    if let subscriber = subscriber?.trimmingCharacters(in: .whitespacesAndNewlines), !subscriber.isEmpty { return subscriber }
    let envValue = environment[WorkspaceOrchestrator.terminalTrackingIDEnvVar]?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let envValue, !envValue.isEmpty { return envValue }
    throw ValidationError("--subscriber is required, or run inside a Spaces terminal so \(WorkspaceOrchestrator.terminalTrackingIDEnvVar) is set.")
}

/// Resolves the automation run id to stamp onto a local `agent spawn` request, read from
/// `SPACES_AUTOMATION_RUN_ID` (trimmed; empty treated as absent). Set by an automation orchestrator on
/// its own terminal so the daemon can attribute the spawned child session to the run that created it. nil
/// when unset, which keeps ordinary interactive spawns unchanged. Called by both the `agent spawn` CLI
/// command and the `spaces_agent_spawn` MCP tool's local-spawn branch, since an MCP-capable orchestrator
/// launched by a script automation inherits the same environment variable and must forward it identically.
func resolvedAutomationRunID(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    guard let envValue = environment[WorkspaceOrchestrator.automationRunIDEnvVar]?.trimmingCharacters(in: .whitespacesAndNewlines), !envValue.isEmpty
    else { return nil }
    return envValue
}

struct AgentSpawnCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "spawn", abstract: "Start a coding agent in a new Spaces terminal and block until it is ready for input.",
        discussion: """
            Spawn returns when the daemon identifies the coding agent in the new terminal and its TUI
            enables bracketed paste, which means it is ready for input — not when it emits a hook signal
            (a promptless Codex never does). Hooks are not required to spawn; they enrich live status
            when present. Spawn delivers no prompt — to give the agent work, the orchestrator sends input
            with `spaces terminal send text <id> <prompt> --submit` (`--submit` is the provider-neutral
            prompt submit across the supported agent TUIs) and confirms progress with
            `spaces terminal tail <id>` / `spaces agent status`; the orchestrator can also see and answer
            any first-run trust, onboarding, or auth dialog that readiness cannot. The command runs
            through an interactive login shell, so it resolves the same binaries a Spaces terminal does.
            If the command ends without ever being detected spawn fails at that moment and reports the
            child's exit and last output; if it keeps running but never becomes ready for input, spawn
            errors at the timeout and leaves the session running for inspection with `spaces terminal tail <id>`.
            --device spawns on a paired device and waits for the same readiness facts over the Device API.
            """)

    @Option(name: .long, help: "Command that launches a supported coding agent (\(CodingAgent.commandListText)).") var command: String
    @Option(name: .long, help: "Workspace ID. Defaults to the workspace containing the current directory. Required with --device.") var workspace:
        String?
    @Option(name: .long, help: "Window or session title. Defaults to the coding agent's name.") var title: String?
    @Option(name: .long, help: "Seconds to wait for the agent to be ready for input before giving up.") var timeout: Int = 90
    @Option(name: .long, help: "Paired device name or ID. Spawns on that device and requires --workspace. Defaults to this machine.") var device:
        String?
    @Flag(name: .long, help: "Emit machine-readable JSON.") var json = false

    func run() throws {
        let context = CLIContext()
        let subscriber = ProcessInfo.processInfo.environment[WorkspaceOrchestrator.terminalTrackingIDEnvVar]?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let subscriberSessionID = (subscriber?.isEmpty == false) ? subscriber : nil
        let automationRunID = resolvedAutomationRunID()
        let result: AgentSpawnResult
        if let record = try SpacesPairedDeviceSelection.target(device) {
            guard let workspace = workspace?.trimmingCharacters(in: .whitespacesAndNewlines), !workspace.isEmpty else {
                throw ValidationError("--workspace is required with --device: a remote spawn cannot infer the workspace from the current directory.")
            }
            // Automation-run attribution is intentionally not forwarded to a remote daemon: the run id names
            // a row in the local daemon's database only. `automationRunID` still stamps the local spawn below.
            result = try performRemoteAgentSpawn(
                device: record, workspace: workspace, command: command, title: title, timeoutSeconds: timeout,
                subscriberSessionID: subscriberSessionID)
        } else {
            result = try performAgentSpawn(
                cwd: context.currentDirectoryPath(), workspace: workspace, command: command, title: title, timeoutSeconds: timeout,
                subscriberSessionID: subscriberSessionID, automationRunID: automationRunID)
        }
        if json {
            try context.output.emitJSON(result)
            return
        }
        context.output.emit(agentSpawnResultLine(result))
    }
}

/// Renders an `agent spawn` result as tab-separated key/value columns, leading with the child terminal
/// session id (the target for `terminal send`, `terminal tail`, `agent status`, and the `open` deep
/// link). A remote result's `deviceID` qualifies the deep link so it resolves on the child's device.
func agentSpawnResultLine(_ result: AgentSpawnResult) -> String {
    [
        result.terminalSessionID, "detected=\(result.detectedAgent)", "workspace=\(result.workspaceID ?? "-")", "subscribed=\(result.subscribed)",
        "open=\(result.open)",
    ].joined(separator: "\t")
}

struct AgentKillCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "kill", abstract: "Terminate a coding-agent session and its terminal.")

    @Argument(help: "Child terminal session ID to terminate.") var session: String
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local sessions.") var device: String?

    func run() throws {
        let context = CLIContext()
        if let record = try SpacesPairedDeviceSelection.target(device) {
            // The remote daemon's `killAgentSession` runs the same notify-then-stop flow as the local
            // `.agentKill`: a hook-signaled child's subscribers are told it exited before its row is
            // deleted, and a not-yet-signaled `.agent`-kind session is terminated — one call covers both.
            let response = try SpacesDeviceClient.killAgentSession(
                sessionID: session, context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            context.output.emit(response.message)
            return
        }
        let response = try TerminalService.sendProfileCommand(.agentKill(.init(sessionID: session)))
        context.output.emit(response.message)
    }
}

struct AgentSubscribeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "subscribe", abstract: "Watch a child coding-agent session from the current (or an explicit) terminal.")

    @Argument(help: "Child terminal session ID to watch.") var session: String
    @Option(name: .long, help: "Subscriber terminal session ID. Defaults to SPACES_TERMINAL_TRACKING_ID.") var subscriber: String?
    @Option(name: .long, help: "Paired device name or ID the child runs on. Records a cross-device watch. Defaults to this machine.") var device:
        String?

    func run() throws {
        let context = CLIContext()
        let subscriberSessionID = try resolvedSubscriberSessionID(subscriber)
        if let record = try SpacesPairedDeviceSelection.target(device) {
            // The subscriber is always a local terminal: the watching daemon (this machine) owns it and
            // does the watching. The child's terminal session id is passed as-is; the local daemon
            // validates it against the remote device and records the cross-device edge.
            let response = try TerminalService.sendProfileCommand(
                .agentSubscribe(
                    .init(
                        subscriberTerminalSessionID: subscriberSessionID, agentSessionID: session, deviceID: record.id,
                        callerProcessID: environmentCallerProcessID(explicit: subscriber))), timeout: 30)
            context.output.emit(response.message)
            return
        }
        let agentRowID = try resolvedAgentRowID(forChildTerminalSessionID: session)
        let response = try TerminalService.sendProfileCommand(
            .agentSubscribe(
                .init(
                    subscriberTerminalSessionID: subscriberSessionID, agentSessionID: agentRowID,
                    callerProcessID: environmentCallerProcessID(explicit: subscriber))), timeout: 5)
        context.output.emit(response.message)
    }
}

struct AgentUnsubscribeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unsubscribe", abstract: "Stop watching a child coding-agent session from the current (or an explicit) terminal.")

    @Argument(help: "Child terminal session ID to stop watching.") var session: String
    @Option(name: .long, help: "Subscriber terminal session ID. Defaults to SPACES_TERMINAL_TRACKING_ID.") var subscriber: String?
    @Option(name: .long, help: "Paired device name or ID the child runs on (for a cross-device watch). Defaults to this machine.") var device: String?

    func run() throws {
        let context = CLIContext()
        let subscriberSessionID = try resolvedSubscriberSessionID(subscriber)
        if let record = try SpacesPairedDeviceSelection.target(device) {
            // A cross-device edge keys on the child's terminal session id, so unsubscribe needs no remote
            // call and works even when the device is offline.
            let response = try TerminalService.sendProfileCommand(
                .agentUnsubscribe(
                    .init(
                        subscriberTerminalSessionID: subscriberSessionID, agentSessionID: session, deviceID: record.id,
                        callerProcessID: environmentCallerProcessID(explicit: subscriber))), timeout: 5)
            context.output.emit(response.message)
            return
        }
        let agentRowID = try resolvedAgentRowID(forChildTerminalSessionID: session)
        let response = try TerminalService.sendProfileCommand(
            .agentUnsubscribe(
                .init(
                    subscriberTerminalSessionID: subscriberSessionID, agentSessionID: agentRowID,
                    callerProcessID: environmentCallerProcessID(explicit: subscriber))), timeout: 5)
        context.output.emit(response.message)
    }
}

struct AgentSignalCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "signal", abstract: "Record a lifecycle event for a Spaces terminal session.")

    @Option(name: .long, help: "Workspace ID. Defaults to SPACES_WORKSPACE_ID.") var workspace: String?
    @Option(name: .long, help: "Spaces terminal session ID. Defaults to SPACES_TERMINAL_TRACKING_ID.") var session: String?
    @Option(
        name: .long,
        help: "The signaling agent's own conversation ID, for agents whose hooks pass it as an argument. Defaults to the ID in the hook payload.")
    var agentSession: String?
    @Option(
        name: .long,
        help:
            "The coding agent whose hook is signaling (\(CodingAgent.allCases.map(\.rawValue).joined(separator: ", "))), for agents whose hook payload needs agent-specific handling."
    ) var agent: String?
    @Argument(
        help: ArgumentHelp("Lifecycle event to record.", discussion: "Allowed values: \(AgentEventType.allValueStrings.joined(separator: ", "))."))
    var type: AgentEventType

    /// The largest hook payload read from stdin. Hook payloads are a handful of fields; the bound is
    /// there so a signal can never be made to buffer an arbitrary amount of whatever else is piped in.
    private static let maximumHookPayloadBytes = 64 * 1024

    func run() throws {
        guard let context = try Self.resolvedSignalContext(workspace: workspace, session: session, environment: ProcessInfo.processInfo.environment)
        else { return }
        let cliContext = CLIContext()
        let signalingAgent = try normalizedNonEmpty(agent).map { raw in
            guard let known = CodingAgent(rawValue: raw) else { throw ValidationError("Unknown coding agent '\(raw)'.") }
            return known
        }
        // An explicit `--agent-session` is how the opencode plugin reports the id, since a plugin runs
        // inside opencode and receives a JavaScript event rather than a payload on stdin. It also means
        // stdin holds nothing to read, so the payload is only consulted when the option is absent. The
        // option names a conversation opencode already holds, so it is reported resumable as it stands.
        let agentSessionKey: AgentHookSessionKeyReport
        if let explicit = normalizedNonEmpty(agentSession) {
            agentSessionKey = .resumable(explicit)
        } else {
            let payload = Self.hookPayloadFromStandardInput()
            // Copilot's `notification` hook has no matcher, so every notification type reaches here; only
            // the ones that mean a dialog is about to wait for the human are a block.
            if signalingAgent == .copilot, type == .blocked, !AgentHookCopilotPayload.reportsBlock(inHookPayload: payload) { return }
            agentSessionKey = AgentHookSessionKey.report(inHookPayload: payload, agent: signalingAgent)
        }
        _ = try TerminalService.sendProfileCommand(
            .agentSignal(
                .init(
                    workspaceID: context.workspaceID, terminalSessionID: context.sessionID, event: type.rawValue, agentSessionKey: agentSessionKey,
                    callerProcessID: environmentCallerProcessID(explicit: session), agent: signalingAgent)))
        cliContext.output.emit("Agent \(type.rawValue): workspace=\(context.workspaceID)")
    }

    /// The hook payload waiting on stdin, or nil when this invocation has no payload to read.
    ///
    /// A terminal on stdin means a person (or a shell) ran the command rather than an agent's hook
    /// runner, so there is nothing to read and reading would block on their keyboard. Everything else
    /// is read to EOF, up to `maximumHookPayloadBytes`; an empty read is simply no payload.
    private static func hookPayloadFromStandardInput() -> Data? {
        guard isatty(FileHandle.standardInput.fileDescriptor) == 0 else { return nil }
        var payload = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while payload.count < maximumHookPayloadBytes {
            let wanted = min(buffer.count, maximumHookPayloadBytes - payload.count)
            let bytesRead = buffer.withUnsafeMutableBytes { read(FileHandle.standardInput.fileDescriptor, $0.baseAddress, wanted) }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                break
            }
            if bytesRead == 0 { break }
            payload.append(contentsOf: buffer[0..<bytesRead])
        }
        return payload.isEmpty ? nil : payload
    }

    /// Resolves the workspace and session to signal for, or `nil` when this is not a Spaces-managed
    /// terminal and the caller supplied nothing — the case that lets globally-installed agent hooks run
    /// harmlessly in any terminal.
    ///
    /// Passing one ID explicitly and not the other is a different situation: the caller meant to name a
    /// session, so silently reporting nothing would hide their mistake. That errors instead.
    static func resolvedSignalContext(workspace: String?, session: String?, environment: [String: String]) throws -> (
        workspaceID: String, sessionID: String
    )? {
        let workspaceID = nonEmpty(workspace) ?? nonEmpty(environment["SPACES_WORKSPACE_ID"])
        let sessionID = nonEmpty(session) ?? nonEmpty(environment[WorkspaceOrchestrator.terminalTrackingIDEnvVar])
        if let workspaceID, let sessionID { return (workspaceID, sessionID) }
        guard nonEmpty(workspace) == nil, nonEmpty(session) == nil else {
            throw ValidationError("--workspace and --session must be given together, or both omitted to use the Spaces terminal environment.")
        }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

/// Claude Code's statusline command, installed by Spaces in place of the user's own (see
/// `AgentStatuslineRelay` in spacesterminalcore). Not meant to be run by hand.
struct AgentStatuslineCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "statusline", abstract: "Record Claude Code's usage limits, then run the statusline command Spaces replaced.")

    @Option(name: .long, help: "Base64 of the statusline command to run with the same input and whose output is the status line.") var chain: String?

    func run() throws {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let status = try AgentStatuslineRelay.relay(
            input: input, chainedCommand: chain.flatMap(AgentStatuslineRelay.decodedChain),
            record: {
                guard let account = ClaudeAccount.load() else { return }
                try ClaudeUsageStore.forCurrentProfile().record(statuslineInput: $0, account: account, now: Date())
            })
        if status != 0 { throw ExitCode(status) }
    }
}

struct MCPCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Run the Spaces MCP stdio server.")

    func run() throws { try SpacesMCPStdioServer().run() }
}

struct PairingWindowPayload: Codable, Sendable, Equatable {
    let name: String
    let hosts: [String]
    let port: Int
    let pairingNonce: String
    let pairingCode: String
    let certificateFingerprint: String
    let expiresAt: String
    let pairingLink: String
    let protocolVersion: Int
    let appVersion: String
}

func pairCommandLines(
    loadControlResponse: () throws -> SpacesDeviceAPIControlResponse = {
        try SpacesDeviceAPIControlClient.openPairingWindowEnsuringCurrentTerminalService()
    }
) throws -> [String] {
    let response = try loadControlResponse()
    guard response.ok else { throw WorkspaceError.invalidArgument(message: response.message) }
    guard let window = response.pairingWindow else { throw WorkspaceError.invalidArgument(message: "spacesd did not return a pairing window.") }
    return pairingWindowLines(window)
}

func pairCommandPayload(
    loadControlResponse: () throws -> SpacesDeviceAPIControlResponse = {
        try SpacesDeviceAPIControlClient.openPairingWindowEnsuringCurrentTerminalService()
    }
) throws -> PairingWindowPayload {
    let response = try loadControlResponse()
    guard response.ok else { throw WorkspaceError.invalidArgument(message: response.message) }
    guard let window = response.pairingWindow else { throw WorkspaceError.invalidArgument(message: "spacesd did not return a pairing window.") }
    return try pairingWindowPayload(window)
}

func pairingWindowLines(_ window: SpacesDevicePairingWindowSnapshot) -> [String] {
    [
        "Spaces pairing window", "link=\(window.linkString)", "code=\(window.code)",
        "expires_at=\(ISO8601DateFormatter().string(from: window.expiresAt))",
    ]
}

func pairingWindowPayload(_ window: SpacesDevicePairingWindowSnapshot) throws -> PairingWindowPayload {
    let link = try SpacesDevicePairingLink.parse(window.linkString)
    return PairingWindowPayload(
        name: link.name, hosts: link.hosts, port: link.port, pairingNonce: link.nonce, pairingCode: link.code,
        certificateFingerprint: link.certificateFingerprint, expiresAt: ISO8601DateFormatter().string(from: window.expiresAt),
        pairingLink: window.linkString, protocolVersion: link.protocolVersion, appVersion: link.appVersion)
}

private func emitPairCommandJSON() throws {
    let payload = try pairCommandPayload()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(payload)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

private func requireProfileWorkspace(_ response: TerminalServiceProfileCommandResponse) throws -> TerminalServiceProfileWorkspaceRecord {
    guard let workspace = response.workspace else { throw ValidationError("spacesd did not return a workspace.") }
    return workspace
}

struct DeviceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "device", abstract: "Manage paired devices.",
        subcommands: [DeviceListCommand.self, DevicePairCommand.self, DeviceRemoveCommand.self])
}

struct DeviceListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List paired devices.")

    func run() throws {
        let devices = try SpacesClientDatabase.defaultDatabase().pairedDevices()
        guard !devices.isEmpty else {
            print("No paired devices.")
            return
        }
        print(SpacesPairedDeviceSelection.deviceRows(devices))
    }
}

struct DevicePairCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pair", abstract: "Open a pairing window for this device, or pair this client with another device.",
        discussion: """
            With no source, opens a pairing window on this device's spacesd daemon and prints its
            spaces://pair link (use --json for machine-readable metadata).

            Provide a source to pair this client with another device:
              --ssh user@host   SSH sugar: fetches the target's pairing link over SSH, then redeems it.
              --link <link>     Redeems a spaces://pair link printed by `spaces device pair` on the target device.
            """)

    @Option(name: .long, help: "SSH destination (user@host or host) of the device to pair.") var ssh: String?
    @Option(name: .long, help: "SSH port. Defaults to 22.") var sshPort: Int?
    @Option(name: .long, help: "A spaces://pair link from the target device's pairing window.") var link: String?
    @Flag(name: .long, help: "When opening a pairing window, print structured metadata for SSH-assisted pairing.") var json = false

    func validate() throws {
        if ssh != nil, link != nil { throw ValidationError("Provide at most one of --ssh or --link.") }
        if ssh == nil, sshPort != nil { throw ValidationError("--ssh-port requires --ssh.") }
        if json, ssh != nil || link != nil { throw ValidationError("--json only applies when opening a pairing window (omit --ssh and --link).") }
    }

    func run() throws {
        // No source: open a pairing window on this device's daemon (the target of an SSH or link pair).
        if ssh == nil, link == nil {
            if json { try emitPairCommandJSON() } else { for line in try pairCommandLines() { print(line) } }
            return
        }
        let result: SpacesRemoteDevicePairingResult
        if let ssh {
            let (sshUser, sshHost) = Self.parsedSSHDestination(ssh)
            let request = SpacesRemoteDevicePairingRequest(
                sshHost: sshHost, sshUser: sshUser, sshPort: sshPort, clientInstallationID: SpacesDevicePairingClient.localMacClientInstallationID(),
                clientBundleID: SpacesDeviceFirstPartyPolicy.macOSBundleID, clientDeviceName: cliDeviceName(), clientAppVersion: AppVersion.short)
            do { result = try SpacesDevicePairingClient.pairRemoteDevice(request) } catch {
                // A Linux device without Spaces installed carries the pinned install one-liner: run the
                // installer over SSH and pair in one go rather than printing a command to run by hand.
                guard let installCommand = Self.automaticInstallCommand(forPairingFailure: error) else { throw error }
                let destination = sshUser.map { "\($0)@\(sshHost)" } ?? sshHost
                print("Spaces is not installed on \(destination). Installing it over SSH (up to 10 minutes)...")
                do { result = try SpacesDevicePairingClient.installSpacesOnRemoteDeviceAndPair(request) } catch {
                    guard Self.isRemoteInstallRunFailure(error) else { throw error }
                    throw RemoteDeviceInstallFailure(underlyingMessage: error.localizedDescription, installCommand: installCommand)
                }
            }
        } else {
            let parsedLink = try SpacesDevicePairingLink.parse(link ?? "")
            result = try SpacesDevicePairingClient.pairDevice(
                link: parsedLink, clientInstallationID: SpacesDevicePairingClient.localMacClientInstallationID(),
                clientBundleID: SpacesDeviceFirstPartyPolicy.macOSBundleID, clientDeviceName: cliDeviceName(), clientAppVersion: AppVersion.short)
        }
        print("Paired \(result.name)\tid=\(result.deviceID)\tendpoint=\(result.host):\(result.port)")
    }

    static func parsedSSHDestination(_ value: String) -> (user: String?, host: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let atIndex = trimmed.firstIndex(of: "@"), atIndex != trimmed.startIndex else { return (nil, trimmed) }
        return (String(trimmed[trimmed.startIndex..<atIndex]), String(trimmed[trimmed.index(after: atIndex)...]))
    }

    /// The install command to run over SSH for a failed pairing attempt, or nil when the failure is not an
    /// installable device. Only a Linux device carries a command; a remote Mac reports Spaces missing with no
    /// command (its app cannot be installed over SSH), so that failure and every other one is rethrown.
    static func automaticInstallCommand(forPairingFailure error: any Error) -> String? {
        guard case SpacesRemoteDevicePairingError.remoteSpacesNotInstalled(_, let linuxInstallCommand) = error else { return nil }
        return linuxInstallCommand
    }

    /// Whether a failure from the combined install-and-pair path came from the installer run itself —
    /// the only failure that re-running the installer by hand can fix.
    /// `installSpacesOnRemoteDeviceAndPair` runs the installer and then pairs, so every other failure it
    /// can raise (an unreachable Device API on the freshly installed daemon, a rejected pairing) happened
    /// after Spaces was installed. Telling the user to run the installer again for those both misdirects
    /// them and hides that the install completed, so they are reported exactly as they were thrown.
    static func isRemoteInstallRunFailure(_ error: any Error) -> Bool {
        guard let pairingError = error as? SpacesRemoteDevicePairingError else { return false }
        switch pairingError {
        case .remoteInstallFailed, .remoteInstallTimedOut: return true
        default: return false
        }
    }
}

/// Raised when the SSH install that pairing started for a bare Linux device fails. It reports the underlying
/// failure and then the exact command to run on the device by hand, so the manual path stays spelled out.
struct RemoteDeviceInstallFailure: LocalizedError {
    let underlyingMessage: String
    let installCommand: String

    static func message(underlyingMessage: String, installCommand: String) -> String {
        "\(underlyingMessage)\nRun the installer on the device, then pair again:\n  \(installCommand)"
    }

    var errorDescription: String? { Self.message(underlyingMessage: underlyingMessage, installCommand: installCommand) }
}

struct DeviceRemoveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "remove", abstract: "Remove a paired device and its stored credential.")

    @Argument(help: "Paired device name or ID.") var device: String

    func run() throws {
        let record = try SpacesPairedDeviceSelection.resolve(device)
        try SpacesClientDatabase.defaultDatabase().deletePairedDevice(id: record.id)
        try SpacesDeviceCredentialStore.deleteToken(deviceID: record.id)
        print("Removed paired device \(record.name) (\(record.id))")
    }
}

struct DaemonCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "daemon", abstract: "Manage the spacesd daemon on this device.", subcommands: [DaemonApplyUpdateCommand.self])
}

struct DaemonApplyUpdateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "apply-update", abstract: "Ask the running daemon to apply a staged binary update in place (running sessions keep running).",
        discussion: """
            Sends the frozen applyStagedUpdate command to this device's spacesd over its local socket.
            The daemon quiesces its terminal sessions, writes a handoff table, and execs its already-staged
            binary at the same pid, so running shells, coding agents, and workspace processes are not
            interrupted. This is the mechanism the Linux installer uses to apply a reinstall without a
            systemd restart; it does not start spacesd and does not retry if the daemon is not reachable.
            """)

    func run() throws {
        let context = CLIContext()
        let socketPath = try TerminalServicePaths.socketPath()
        guard FileManager.default.fileExists(atPath: socketPath) else {
            throw WorkspaceError.invalidArgument(message: "spacesd is not running for this user. Expected daemon socket at \(socketPath).")
        }
        let response = try TerminalServiceClient.send(
            request: TerminalServiceRequest(command: .applyStagedUpdate), socketPath: socketPath, timeout: 5)
        guard response.ok else { throw TerminalServiceError.requestFailed(response.message) }
        context.output.emit(response.message)
    }
}

struct TerminalCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "terminal", abstract: "Manage Spaces terminal sessions.",
        subcommands: [
            TerminalListCommand.self, TerminalCreateCommand.self, TerminalSendCommand.self, TerminalTailCommand.self, TerminalShowCommand.self,
            TerminalStopCommand.self,
        ])
}

struct TerminalListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List available Spaces terminal sessions.")

    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local sessions.") var device: String?

    func run() throws {
        let rows: [String]
        if let record = try SpacesPairedDeviceSelection.target(device) {
            let sessions = try SpacesDeviceClient.terminalSessions(context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp()))
            rows = sessions.map { "\($0.id)\tstate=\($0.state.rawValue)\tcwd=\($0.workingDirectory)" }
        } else {
            let sessions = try TerminalService.sendProfileCommand(.terminalList, timeout: 5).terminalSessions ?? []
            rows = terminalSessionRows(sessions)
        }
        if rows.isEmpty {
            print("No terminal sessions.")
            return
        }

        for row in rows { print(row) }
    }
}

/// The CLI presents the same per-profile client identity as the GUI app, so a device paired from
/// either surface is usable from both.
func cliDeviceClientApp() -> SpacesDeviceClientApp { SpacesDeviceClient.macOSClientApp(deviceName: cliDeviceName(), appVersion: AppVersion.short) }

func cliDeviceName() -> String {
    #if os(macOS)
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    #else
        ProcessInfo.processInfo.hostName
    #endif
}

func terminalSessionRows(_ sessions: [TerminalServiceSessionSummary]) -> [String] {
    sessions.map { session in "\(session.id)\tstate=\(session.state.rawValue)\tcwd=\(session.workingDirectory)" }
}

func availableTerminalSessionRows(fileManager: FileManager = .default) throws -> [String] {
    try TerminalSessionCatalog.listLiveSessions(fileManager: fileManager).map {
        "\($0.sessionID)\tstate=\($0.runtimeState.state.rawValue)\tcwd=\($0.effectiveWorkingDirectory)"
    }
}

struct TerminalCreateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "create", abstract: "Create an ad hoc terminal session in a workspace.")

    @Option(name: .long, help: "Workspace ID. Defaults to the workspace containing the current directory.") var workspace: String?

    @Option(name: .long, help: "Shell command to run inside the terminal session. If omitted, starts a login shell.") var command: String?

    @Option(name: .long, help: "Window or session title to track.") var title: String?

    func run() throws {
        let context = CLIContext()
        // This RPC synchronously launches the terminal session (Ghostty spawn, workspace setup),
        // unlike other profile commands' quick metadata reads/writes, so it needs the same
        // SPACESD_CREATE_TIMEOUT-configurable budget as the old direct TerminalService.createSession
        // path — the default 15s profile-command timeout can trip before a slow launch finishes,
        // even though the daemon keeps creating the session in the background.
        let response = try TerminalService.sendProfileCommand(
            .terminalCommand(.init(cwd: context.currentDirectoryPath(), workspaceID: workspace, command: command, title: title)),
            timeout: TerminalService.createSessionRequestTimeout())
        guard let session = response.terminalSession else {
            throw WorkspaceError.invalidArgument(message: "spacesd did not return a terminal session.")
        }
        context.output.emit(
            "Started terminal session \(session.id)\ttitle=\(session.title)\tbackend=\(session.backend.rawValue)\tlocation=local\tcwd=\(session.workingDirectory)"
        )
    }
}

struct TerminalSendCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "send", abstract: "Send text or raw bytes to a Spaces terminal session.",
        subcommands: [TerminalSendTextCommand.self, TerminalSendBytesCommand.self])
}

struct TerminalSendTextCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "text", abstract: "Send UTF-8 text to a Spaces terminal session.")

    @Argument(help: "Terminal session ID.") var sessionID: String
    @Argument(help: "Text to send.") var text: String
    @Flag(
        name: .long,
        help:
            "Submit the text: send it as a paste, then a separate Enter keystroke (carriage return) so every supported agent TUI (Claude Code, Codex, OpenCode) runs the line instead of leaving it as an unsubmitted paste."
    ) var submit = false
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local sessions.") var device: String?

    func run() throws { try runTerminalSend(.text(text), sessionID: sessionID, appendNewline: submit, device: device) }
}

struct TerminalSendBytesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "bytes", abstract: "Send decimal byte values to a Spaces terminal session.")

    @Argument(help: "Terminal session ID.") var sessionID: String
    @Argument(help: "Decimal byte value from 0 through 255.") var byte: TerminalByteArgument
    @Argument(help: "Additional decimal byte values from 0 through 255.") var additionalBytes: [TerminalByteArgument] = []
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local sessions.") var device: String?

    var bytes: [TerminalByteArgument] { [byte] + additionalBytes }

    func run() throws { try runTerminalSend(.bytes(Data(bytes.map(\.value))), sessionID: sessionID, appendNewline: false, device: device) }
}

struct TerminalByteArgument: ExpressibleByArgument, Equatable {
    let value: UInt8

    init?(argument: String) {
        guard !argument.isEmpty, argument.allSatisfy(\.isNumber), let intValue = Int(argument), (0...255).contains(intValue) else { return nil }
        value = UInt8(intValue)
    }
}

private func runTerminalSend(_ input: TerminalProfileInput, sessionID: String, appendNewline: Bool, device: String?) throws {
    let record = try SpacesPairedDeviceSelection.target(device)
    _ = try sendTerminalInput(input, sessionID: sessionID, appendNewline: appendNewline, device: record)
    print(record.map { "Sent input to terminal session \(sessionID) on \($0.name)" } ?? "Sent input to terminal session \(sessionID)")
}

struct TerminalTailCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tail", abstract: "Show recent rendered output, omitting inline suggestions in identified agent sessions.")

    @Argument(help: "Terminal session ID.") var sessionID: String
    @Option(name: .long, help: "Number of lines to print.") var lines: Int = 20
    @Option(name: .long, help: "Paired device name or ID. Defaults to this machine's local sessions.") var device: String?

    func run() throws {
        if let record = try SpacesPairedDeviceSelection.target(device) {
            print(
                try SpacesDeviceClient.tailTerminalOutput(
                    sessionID: sessionID, lines: lines, context: DeviceRequestContext(device: record, clientApp: cliDeviceClientApp())))
            return
        }
        let startedAt = Date()
        let paths = try TerminalSessionPaths.forSession(id: sessionID)
        guard FileManager.default.fileExists(atPath: paths.outputPath) else {
            throw WorkspaceError.invalidArgument(message: "Terminal session '\(sessionID)' has no output yet.")
        }
        let tailed = try TerminalOutputTail.tail(path: paths.outputPath, lineCount: lines)
        TerminalPerformance.logMetric(
            "terminal_tail_command", target: "session=\(sessionID)", elapsedMS: TerminalPerformance.elapsedMS(since: startedAt), success: true,
            detail: "lines=\(lines) output_chars=\(tailed.count)")
        print(tailed)
    }
}

/// Fails loudly when no Spaces app instance holds this profile's app-owner lease, instead of letting a
/// fire-and-forget IPC notification go out with nothing listening for it.
/// `SpacesLeaseCoordinator.currentProfileAppOwner` is the canonical owner lookup: profile-scoped (never
/// "any SpacesApp on the machine") and pid-liveness-checked, the same one `spacese2e profile-app-owner`
/// and desktop-control arbitration rely on, so "running" means the same thing everywhere it's asked.
///
/// Known honesty gap, accepted: the app acquires the app-owner lease before `app.run()` and registers
/// its IPC observer in `applicationDidFinishLaunching` (removing the observer before releasing the
/// lease at termination), so a `spaces terminal show` landing inside the launch or termination window
/// still passes this guard while its notification reaches nobody. Left as-is because the window is
/// brief, a rerun self-heals, and closing it would require an acknowledgement round-trip over IPC
/// beyond the minimal liveness check this guard is scoped to.
func requireRunningAppInstance(profile: SpacesProfile? = nil, fileManager: FileManager = .default) throws {
    guard try SpacesLeaseCoordinator.currentProfileAppOwner(profile: profile, fileManager: fileManager) != nil else {
        throw WorkspaceError.invalidArgument(
            message: "No Spaces app instance is running for this profile. Launch Spaces, then run `spaces terminal show` again.")
    }
}

struct TerminalShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Open a native Spaces window for a terminal session.")

    @Argument(help: "Terminal session ID.") var sessionID: String

    func run() throws {
        #if os(macOS)
            let paths = try TerminalSessionPaths.forSession(id: sessionID)
            guard (try? TerminalSessionPersistence.readLaunchConfiguration(paths: paths)) != nil else {
                throw WorkspaceError.invalidArgument(message: "Terminal session '\(sessionID)' does not exist.")
            }
            try requireRunningAppInstance()
            let requestID = UUID().uuidString
            try postCLIIPCNotification(
                name: IPCNotification.openTerminalSessionWindow,
                userInfo: [
                    IPCNotification.terminalSessionIDUserInfoKey: sessionID,
                    IPCNotification.terminalAttachmentModeUserInfoKey: TerminalAttachmentMode.owner.rawValue,
                    IPCNotification.terminalOpenFocusIntentUserInfoKey: TerminalOpenFocusIntent.focus.rawValue,
                    IPCNotification.focusRequestIDUserInfoKey: requestID,
                ])
            print("Requested owner terminal window for session \(sessionID)")
        #else
            throw WorkspaceError.invalidArgument(message: "Native Spaces terminal windows are only available on macOS.")
        #endif
    }
}

struct TerminalStopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop", abstract: "End a terminal session on this machine, the way stopping its runtime target does.")

    @Argument(help: "Terminal session ID.") var sessionID: String

    func run() throws {
        let context = CLIContext()
        let response = try TerminalService.sendProfileCommand(.terminalStop(sessionID: sessionID), timeout: longRunningProfileCommandTimeout)
        context.output.emit(response.message)
    }
}

enum AgentEventType: String, CaseIterable, ExpressibleByArgument {
    case `init` = "init"
    case working = "working"
    case blocked = "blocked"
    case done = "done"
    case exit = "exit"

    static let allValueStrings = allCases.map(\.rawValue)

    var status: AgentWindowStatus {
        switch self {
        case .`init`: .idle
        case .working: .spinning
        case .blocked: .waiting
        case .done: .done
        case .exit: .idle
        }
    }
}

#if os(macOS)
    private func postCLIIPCNotification(name: Notification.Name, userInfo: [String: String]? = nil) throws {
        try IPCNotification.post(name, userInfo: userInfo)
    }
#endif
