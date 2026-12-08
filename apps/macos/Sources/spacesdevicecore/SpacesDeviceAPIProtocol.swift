import Foundation
import spacesterminalcore

public enum SpacesDeviceFirstPartyPolicy {
    public static let iosBundleID = "dev.usespaces.spacesmobile"
    public static let macOSBundleID = "dev.usespaces.spaces"
    public static let allowedBundleID = iosBundleID

    public static func allows(bundleID: String) -> Bool { bundleID == iosBundleID || bundleID == macOSBundleID }
}

public struct SpacesDeviceClientApp: Codable, Sendable, Equatable {
    public let installationID: String
    public let bundleID: String
    public let platform: String
    public let deviceName: String
    public let appVersion: String?

    public init(installationID: String, bundleID: String, platform: String, deviceName: String, appVersion: String?) {
        self.installationID = installationID
        self.bundleID = bundleID
        self.platform = platform
        self.deviceName = deviceName
        self.appVersion = appVersion
    }
}

public struct SpacesDeviceServiceDefinition: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct SpacesDeviceProcessTemplate: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String?
    public let command: String
    public let kind: String?
    public let onExit: String

    public init(id: String, name: String?, command: String, kind: String? = nil, onExit: String = "none") {
        self.id = id
        self.name = name
        self.command = command
        self.kind = kind
        self.onExit = onExit
    }
}

public struct SpacesDeviceBrowserSession: Codable, Sendable, Equatable {
    public let name: String?
    public let url: String?

    public init(name: String? = nil, url: String? = nil) {
        self.name = name
        self.url = url
    }
}

public struct SpacesDeviceWorkspaceConfig: Codable, Sendable, Equatable {
    public let stopScript: String?
    public let ports: [SpacesDeviceServiceDefinition]
    public let processes: [SpacesDeviceProcessTemplate]
    public let browserSessions: [SpacesDeviceBrowserSession]
    public let resolvedBrowserSessions: [SpacesDeviceBrowserSession]

    public init(
        stopScript: String? = nil, ports: [SpacesDeviceServiceDefinition] = [], processes: [SpacesDeviceProcessTemplate] = [],
        browserSessions: [SpacesDeviceBrowserSession] = [], resolvedBrowserSessions: [SpacesDeviceBrowserSession] = []
    ) {
        self.stopScript = stopScript
        self.ports = ports
        self.processes = processes
        self.browserSessions = browserSessions
        self.resolvedBrowserSessions = resolvedBrowserSessions
    }

    private enum CodingKeys: String, CodingKey {
        case stopScript
        case ports
        case processes
        case browserSessions
        case resolvedBrowserSessions
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        stopScript = try container.decodeIfPresent(String.self, forKey: .stopScript)
        ports = try container.decodeIfPresent([SpacesDeviceServiceDefinition].self, forKey: .ports) ?? []
        processes = try container.decodeIfPresent([SpacesDeviceProcessTemplate].self, forKey: .processes) ?? []
        browserSessions = try container.decodeIfPresent([SpacesDeviceBrowserSession].self, forKey: .browserSessions) ?? []
        resolvedBrowserSessions = try container.decodeIfPresent([SpacesDeviceBrowserSession].self, forKey: .resolvedBrowserSessions) ?? []
    }
}

public struct SpacesDeviceProjectConfig: Codable, Sendable, Equatable {
    public let setupScript: String?
    public let stopScript: String?
    public let ports: [SpacesDeviceServiceDefinition]
    public let processes: [SpacesDeviceProcessTemplate]
    public let browserSessions: [SpacesDeviceBrowserSession]

    public init(
        setupScript: String? = nil, stopScript: String? = nil, ports: [SpacesDeviceServiceDefinition] = [],
        processes: [SpacesDeviceProcessTemplate] = [], browserSessions: [SpacesDeviceBrowserSession] = []
    ) {
        self.setupScript = setupScript
        self.stopScript = stopScript
        self.ports = ports
        self.processes = processes
        self.browserSessions = browserSessions
    }

    private enum CodingKeys: String, CodingKey {
        case setupScript
        case stopScript
        case ports
        case processes
        case browserSessions
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        setupScript = try container.decodeIfPresent(String.self, forKey: .setupScript)
        stopScript = try container.decodeIfPresent(String.self, forKey: .stopScript)
        ports = try container.decodeIfPresent([SpacesDeviceServiceDefinition].self, forKey: .ports) ?? []
        processes = try container.decodeIfPresent([SpacesDeviceProcessTemplate].self, forKey: .processes) ?? []
        browserSessions = try container.decodeIfPresent([SpacesDeviceBrowserSession].self, forKey: .browserSessions) ?? []
    }
}

public struct SpacesDeviceAssignedPort: Codable, Sendable, Equatable {
    public let name: String
    public let port: Int
    /// Derived service URL (`http://<service>.<workspace-slug>.localhost:<routerPort>`), computed by
    /// the daemon which owns the workspace slug and router port. Empty if not provided.
    public let url: String

    public init(name: String, port: Int, url: String = "") {
        self.name = name
        self.port = port
        self.url = url
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case port
        case url
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        port = try container.decode(Int.self, forKey: .port)
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
    }
}

public enum SpacesDeviceWorkspaceSetupStatus: String, Codable, Sendable, Equatable {
    case pending
    case running
    case succeeded
    case failed
}

public struct SpacesDeviceWorkspaceSetupState: Codable, Sendable, Equatable {
    public let status: SpacesDeviceWorkspaceSetupStatus
    public let errorMessage: String?
    public let startedAt: String?
    public let finishedAt: String?
    public let exitCode: Int?
    public let logPath: String?
    /// Recent setup-log output, captured by the owning daemon. Carried in the overview so a client
    /// (including a remote one that cannot read the daemon's log file by path) can render live setup
    /// progress. Populated only while setup is running or after it failed.
    public let logTail: String?

    public init(
        status: SpacesDeviceWorkspaceSetupStatus, errorMessage: String? = nil, startedAt: String? = nil, finishedAt: String? = nil,
        exitCode: Int? = nil, logPath: String? = nil, logTail: String? = nil
    ) {
        self.status = status
        self.errorMessage = errorMessage
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.exitCode = exitCode
        self.logPath = logPath
        self.logTail = logTail
    }
}

public struct SpacesDeviceProjectSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let dir: String
    public let isGitRepo: Bool
    public let defaultBranch: String?
    /// Whether this is an ordinary project or the daemon's own home project. Clients read it to pick
    /// the home row's glyph and to leave out the surfaces a home project does not have.
    public let kind: ProjectKind
    public let isHidden: Bool
    public let config: SpacesDeviceProjectConfig

    public init(
        id: String, name: String, dir: String, isGitRepo: Bool, defaultBranch: String?, kind: ProjectKind = .standard, isHidden: Bool = false,
        config: SpacesDeviceProjectConfig = SpacesDeviceProjectConfig()
    ) {
        self.id = id
        self.name = name
        self.dir = dir
        self.isGitRepo = isGitRepo
        self.defaultBranch = defaultBranch
        self.kind = kind
        self.isHidden = isHidden
        self.config = config
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case dir
        case isGitRepo
        case defaultBranch
        case kind
        case isHidden
        case config
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        dir = try container.decode(String.self, forKey: .dir)
        isGitRepo = try container.decode(Bool.self, forKey: .isGitRepo)
        defaultBranch = try container.decodeIfPresent(String.self, forKey: .defaultBranch)
        kind = try container.decodeIfPresent(ProjectKind.self, forKey: .kind) ?? .standard
        isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        config = try container.decodeIfPresent(SpacesDeviceProjectConfig.self, forKey: .config) ?? SpacesDeviceProjectConfig()
    }
}

public enum SpacesDeviceRunState: String, Codable, Sendable, Equatable, Hashable {
    case notStarted
    case running
    case exited
}

public enum SpacesDeviceCodingAgentActivityState: String, Codable, Sendable, Equatable, Hashable {
    case idle
    case spinning
    case waiting
    case done
    /// The agent process ended while its terminal session stayed open. Mirrors `AgentWindowStatus.exited`
    /// over the wire; behaves like `idle` (no alert, not active) but reads as a distinct, gone state.
    case exited
}

public struct SpacesDeviceWorkspaceProcessRow: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceID: String
    public let name: String
    public let command: String
    public let templateID: String?
    public let processID: String?
    public let sessionID: String?
    public let runState: SpacesDeviceRunState
    /// ISO-8601 timestamp the process exited, when known. Drives attention-alert recency without
    /// the client opening the daemon database.
    public let exitedAt: String?
    public let canRun: Bool
    public let canStop: Bool
    public let canRestart: Bool

    public init(
        id: String, workspaceID: String, name: String, command: String, templateID: String? = nil, processID: String?, sessionID: String?,
        runState: SpacesDeviceRunState, exitedAt: String? = nil, canRun: Bool, canStop: Bool, canRestart: Bool
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.name = name
        self.command = command
        self.templateID = templateID
        self.processID = processID
        self.sessionID = sessionID
        self.runState = runState
        self.exitedAt = exitedAt
        self.canRun = canRun
        self.canStop = canStop
        self.canRestart = canRestart
    }
}

public struct SpacesDeviceWorkspaceCodingAgentRow: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceID: String
    public let name: String
    /// The title the agent's terminal last reported (OSC 0/2), nil when its session has reported none or
    /// the row has no session behind it. Read exactly as the terminal row's `liveTitle` is: the name says
    /// which agent this is, the live title says what it is doing.
    public let liveTitle: String?
    public let command: String
    public let agentID: String?
    public let sessionID: String?
    public let runState: SpacesDeviceRunState
    public let activityState: SpacesDeviceCodingAgentActivityState
    /// ISO-8601 timestamp of the agent session's last state change, when known. Drives
    /// attention-alert recency and dismissal identity without the client opening the daemon database.
    public let updatedAt: String?
    /// The agent's whole brief as markdown, nil when it has none. The overview carries the full text rather
    /// than the headline the orchestration rows carry: this row is what a client renders the brief pane
    /// from, and the overview stream already pushes it on every database change, so a brief write reaches
    /// every open pane without a separate read.
    public let brief: String?
    /// When the brief was last written or cleared, nil when it never was. Kept apart from `updatedAt`, which
    /// a brief write never moves.
    public let briefUpdatedAt: String?
    public let canStop: Bool
    /// The pinned thread this row is the running agent of, nil for an unpinned row.
    public let pinID: String?
    /// Why this row cannot be pinned, nil when it can. A pinned row reports `conversationPinned`.
    public let pinUnavailableReason: SpacesDeviceAgentPinUnavailableReason?

    public init(
        id: String, workspaceID: String, name: String, command: String, agentID: String?, sessionID: String?, runState: SpacesDeviceRunState,
        activityState: SpacesDeviceCodingAgentActivityState, updatedAt: String? = nil, brief: String?, briefUpdatedAt: String?, canStop: Bool,
        liveTitle: String? = nil, pinID: String? = nil, pinUnavailableReason: SpacesDeviceAgentPinUnavailableReason? = nil
    ) {
        self.pinID = pinID
        self.pinUnavailableReason = pinUnavailableReason
        self.id = id
        self.workspaceID = workspaceID
        self.name = name
        self.liveTitle = liveTitle
        self.command = command
        self.agentID = agentID
        self.sessionID = sessionID
        self.runState = runState
        self.activityState = activityState
        self.updatedAt = updatedAt
        self.brief = brief
        self.briefUpdatedAt = briefUpdatedAt
        self.canStop = canStop
    }
}

public struct SpacesDeviceWorkspaceTerminalRow: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let workspaceID: String
    /// The row's stable name: what the user renamed the terminal to, else the name it was launched
    /// under (`shell-1`). It changes only when the user changes it.
    public let title: String
    /// The title the program running in this terminal last reported (OSC 0/2), nil when it has reported
    /// none. Clients show it as the row's secondary text beside `title`, which it never replaces: the
    /// name says which terminal this is, the live title says what it is doing.
    public let liveTitle: String?
    public let workingDirectory: String
    public let sessionID: String?
    public let runState: SpacesDeviceRunState
    public let canOpenTerminal: Bool
    public let canStop: Bool

    public init(
        id: String, workspaceID: String, title: String, workingDirectory: String, sessionID: String?, runState: SpacesDeviceRunState,
        canOpenTerminal: Bool, canStop: Bool = false, liveTitle: String? = nil
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.title = title
        self.liveTitle = liveTitle
        self.workingDirectory = workingDirectory
        self.sessionID = sessionID
        self.runState = runState
        self.canOpenTerminal = canOpenTerminal
        self.canStop = canStop
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case workspaceID
        case title
        case liveTitle
        case workingDirectory
        case sessionID
        case runState
        case canOpenTerminal
        case canStop
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        title = try container.decode(String.self, forKey: .title)
        liveTitle = try container.decodeIfPresent(String.self, forKey: .liveTitle)
        workingDirectory = try container.decode(String.self, forKey: .workingDirectory)
        sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
        runState = try container.decode(SpacesDeviceRunState.self, forKey: .runState)
        canOpenTerminal = try container.decode(Bool.self, forKey: .canOpenTerminal)
        canStop = try container.decodeIfPresent(Bool.self, forKey: .canStop) ?? false
    }
}

public struct SpacesDeviceWorkspaceSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let projectID: String
    public let projectName: String
    /// Denormalized beside `projectName` so a list row can name and draw the workspace without
    /// looking its project up.
    public let projectKind: ProjectKind
    public let branch: String?
    public let baseBranch: String?
    public let dir: String
    public let isRunning: Bool
    public let isHidden: Bool
    public let isDefault: Bool
    public let notes: String?
    /// The owning daemon's verdict on whether this workspace still holds any tracked runtime
    /// (`WorkspaceOrchestrator.hasTrackedRuntimeIndicators`), carried per workspace so every client reads
    /// the one answer. The rows below cannot answer it: a pane whose terminal has ended keeps its row so
    /// its output stays readable, and only the daemon can read that session's persisted end state.
    public let hasTrackedRuntimeIndicators: Bool
    public let assignedPorts: [SpacesDeviceAssignedPort]
    /// Environment variables the daemon injects into every process and terminal of this workspace
    /// (workspace/project identity and per-service port/host/URL vars), computed authoritatively by
    /// the owning daemon so the settings dialog can display the exact values processes receive.
    public let environment: [String: String]
    public let setupState: SpacesDeviceWorkspaceSetupState?
    public let config: SpacesDeviceWorkspaceConfig
    public let processRows: [SpacesDeviceWorkspaceProcessRow]
    public let codingAgentRows: [SpacesDeviceWorkspaceCodingAgentRow]
    /// Every pinned thread of the workspace in pin order (oldest first), running or not.
    public let pinnedThreads: [SpacesDeviceWorkspacePinnedThread]
    public let terminalRows: [SpacesDeviceWorkspaceTerminalRow]

    public init(
        id: String, projectID: String, projectName: String, projectKind: ProjectKind = .standard, branch: String?, baseBranch: String?, dir: String,
        isRunning: Bool, isHidden: Bool, isDefault: Bool, notes: String? = nil, hasTrackedRuntimeIndicators: Bool,
        assignedPorts: [SpacesDeviceAssignedPort] = [], environment: [String: String] = [:], setupState: SpacesDeviceWorkspaceSetupState? = nil,
        config: SpacesDeviceWorkspaceConfig = SpacesDeviceWorkspaceConfig(), processRows: [SpacesDeviceWorkspaceProcessRow] = [],
        codingAgentRows: [SpacesDeviceWorkspaceCodingAgentRow] = [], pinnedThreads: [SpacesDeviceWorkspacePinnedThread] = [],
        terminalRows: [SpacesDeviceWorkspaceTerminalRow] = []
    ) {
        self.pinnedThreads = pinnedThreads
        self.id = id
        self.projectID = projectID
        self.projectName = projectName
        self.projectKind = projectKind
        self.branch = branch
        self.baseBranch = baseBranch
        self.dir = dir
        self.isRunning = isRunning
        self.isHidden = isHidden
        self.isDefault = isDefault
        self.notes = notes
        self.hasTrackedRuntimeIndicators = hasTrackedRuntimeIndicators
        self.assignedPorts = assignedPorts
        self.environment = environment
        self.setupState = setupState
        self.config = config
        self.processRows = processRows
        self.codingAgentRows = codingAgentRows
        self.terminalRows = terminalRows
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case projectID
        case projectName
        case projectKind
        case branch
        case baseBranch
        case dir
        case isRunning
        case isHidden
        case isDefault
        case notes
        case hasTrackedRuntimeIndicators
        case assignedPorts
        case environment
        case setupState
        case config
        case processRows
        case codingAgentRows
        case pinnedThreads
        case terminalRows
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        projectID = try container.decode(String.self, forKey: .projectID)
        projectName = try container.decode(String.self, forKey: .projectName)
        projectKind = try container.decodeIfPresent(ProjectKind.self, forKey: .projectKind) ?? .standard
        branch = try container.decodeIfPresent(String.self, forKey: .branch)
        baseBranch = try container.decodeIfPresent(String.self, forKey: .baseBranch)
        dir = try container.decode(String.self, forKey: .dir)
        isRunning = try container.decode(Bool.self, forKey: .isRunning)
        isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        // Required, unlike the tolerant decodes around it: neither default is safe (false suppresses a real
        // leftovers warning, true restores the one an ended pane used to raise), and peers negotiate the
        // wire version in lockstep, so anything speaking this contract sends the key.
        hasTrackedRuntimeIndicators = try container.decode(Bool.self, forKey: .hasTrackedRuntimeIndicators)
        assignedPorts = try container.decodeIfPresent([SpacesDeviceAssignedPort].self, forKey: .assignedPorts) ?? []
        environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        setupState = try container.decodeIfPresent(SpacesDeviceWorkspaceSetupState.self, forKey: .setupState)
        config = try container.decodeIfPresent(SpacesDeviceWorkspaceConfig.self, forKey: .config) ?? SpacesDeviceWorkspaceConfig()
        processRows = try container.decodeIfPresent([SpacesDeviceWorkspaceProcessRow].self, forKey: .processRows) ?? []
        codingAgentRows = try container.decodeIfPresent([SpacesDeviceWorkspaceCodingAgentRow].self, forKey: .codingAgentRows) ?? []
        pinnedThreads = try container.decode([SpacesDeviceWorkspacePinnedThread].self, forKey: .pinnedThreads)
        terminalRows = try container.decodeIfPresent([SpacesDeviceWorkspaceTerminalRow].self, forKey: .terminalRows) ?? []
    }

    /// Name shown to users, derived by the owning project's kind so every client names a workspace the
    /// same way: the home project's single workspace shows `~` rather than the home folder's name, which
    /// would otherwise be the account's user name.
    public var displayName: String { projectKind.workspaceDisplayName(branch: branch, dir: dir) }
}

public enum SpacesDeviceTerminalSessionRowKind: String, Codable, Sendable, Equatable {
    case liveSession
    case process
    case agent
}

public struct SpacesDeviceTerminalSessionSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    /// The session's stable name: the user's rename when set, else the name it was launched under. A
    /// session that backs a configured process or coding agent is named by that config entry.
    public let title: String
    /// The title the program in this session last reported (OSC 0/2), nil when it reported none, and
    /// always nil for a configured process's session, which is described by the command its configured
    /// entry names rather than by what the program prints.
    public let liveTitle: String?
    public let workingDirectory: String
    /// Shell and launch command from the session's persisted launch configuration, so a
    /// device-backed window shows the same shell/command the daemon launched with rather
    /// than a hard-coded default.
    public let shell: String
    public let command: String?
    /// Readable argv for the already-inspected foreground process. It is nil when the daemon has no
    /// foreground sample and is separate from `liveTitle`, which is reported by the terminal program.
    public let foregroundCommand: String?
    public let state: TerminalSessionState
    public let backend: TerminalSessionBackendKind
    public let lifetimePolicy: TerminalSessionLifetimePolicy
    public let servicePID: Int32
    public let childPID: Int32?
    public let workspaceID: String
    public let workspaceTitle: String?
    public let projectID: String?
    public let projectName: String?
    public let createdAt: String
    public let updatedAt: String
    public let isControlAvailable: Bool
    public let isSubscriptionAvailable: Bool
    public let attachmentSnapshot: TerminalSessionAttachmentSnapshot
    public let rowKind: SpacesDeviceTerminalSessionRowKind
    public let rowSourceID: String?
    public let hasFinalRender: Bool
    /// Raw value of the coding-agent kind the daemon's foreground classifier reports for this session's
    /// live runtime state, or nil when none is detected. Carries the daemon's foreground detection over
    /// the wire so a remote `spaces agent spawn` can poll detection-based readiness (the local CLI reads
    /// the same detection from `.terminalList`); it reports a detected kind even before the session's
    /// first hook signal, when no agent-orchestration row exists yet.
    public let foregroundDetectedAgentKind: String?
    /// Whether the program running in this session has bracketed paste (DECSET 2004) enabled, as the
    /// daemon's live runtime state reports it. Carried over the wire for the same reason
    /// `foregroundDetectedAgentKind` is: a remote `spaces agent spawn` waits for the spawned agent to be
    /// ready for input, and readiness is the agent being identified AND its interface having taken the
    /// terminal over — process identity alone precedes the composer by a second or two.
    public let bracketedPasteActive: Bool
    /// When this session's program last rang the terminal bell, as the daemon recorded it (nil until a
    /// bell arrives). Clients derive a bell alert from it and use its value as the alert's dismissal
    /// identity; the daemon coalesces repeats so the value only moves for a bell worth re-raising.
    public let bellAt: String?

    public init(
        id: String, title: String, liveTitle: String? = nil, workingDirectory: String, shell: String, command: String?, state: TerminalSessionState,
        backend: TerminalSessionBackendKind, lifetimePolicy: TerminalSessionLifetimePolicy, servicePID: Int32, childPID: Int32?, workspaceID: String,
        workspaceTitle: String?, projectID: String?, projectName: String?, createdAt: String, updatedAt: String, isControlAvailable: Bool,
        isSubscriptionAvailable: Bool, attachmentSnapshot: TerminalSessionAttachmentSnapshot,
        rowKind: SpacesDeviceTerminalSessionRowKind = .liveSession, rowSourceID: String? = nil, hasFinalRender: Bool = false,
        foregroundDetectedAgentKind: String? = nil, foregroundCommand: String? = nil, bellAt: String? = nil, bracketedPasteActive: Bool = false
    ) {
        self.id = id
        self.title = title
        self.liveTitle = liveTitle
        self.workingDirectory = workingDirectory
        self.shell = shell
        self.command = command
        self.foregroundCommand = foregroundCommand
        self.state = state
        self.backend = backend
        self.lifetimePolicy = lifetimePolicy
        self.servicePID = servicePID
        self.childPID = childPID
        self.workspaceID = workspaceID
        self.workspaceTitle = workspaceTitle
        self.projectID = projectID
        self.projectName = projectName
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isControlAvailable = isControlAvailable
        self.isSubscriptionAvailable = isSubscriptionAvailable
        self.attachmentSnapshot = attachmentSnapshot
        self.rowKind = rowKind
        self.rowSourceID = rowSourceID
        self.hasFinalRender = hasFinalRender
        self.foregroundDetectedAgentKind = foregroundDetectedAgentKind
        self.bracketedPasteActive = bracketedPasteActive
        self.bellAt = bellAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case liveTitle
        case workingDirectory
        case shell
        case command
        case foregroundCommand
        case state
        case backend
        case lifetimePolicy
        case servicePID
        case childPID
        case workspaceID
        case workspaceTitle
        case projectID
        case projectName
        case createdAt
        case updatedAt
        case isControlAvailable
        case isSubscriptionAvailable
        case attachmentSnapshot
        case rowKind
        case rowSourceID
        case hasFinalRender
        case foregroundDetectedAgentKind
        case bracketedPasteActive
        case bellAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        liveTitle = try container.decodeIfPresent(String.self, forKey: .liveTitle)
        workingDirectory = try container.decode(String.self, forKey: .workingDirectory)
        shell = try container.decode(String.self, forKey: .shell)
        command = try container.decodeIfPresent(String.self, forKey: .command)
        foregroundCommand = try container.decodeIfPresent(String.self, forKey: .foregroundCommand)
        state = try container.decode(TerminalSessionState.self, forKey: .state)
        backend = try container.decode(TerminalSessionBackendKind.self, forKey: .backend)
        lifetimePolicy = try container.decode(TerminalSessionLifetimePolicy.self, forKey: .lifetimePolicy)
        servicePID = try container.decode(Int32.self, forKey: .servicePID)
        childPID = try container.decodeIfPresent(Int32.self, forKey: .childPID)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        workspaceTitle = try container.decodeIfPresent(String.self, forKey: .workspaceTitle)
        projectID = try container.decodeIfPresent(String.self, forKey: .projectID)
        projectName = try container.decodeIfPresent(String.self, forKey: .projectName)
        createdAt = try container.decode(String.self, forKey: .createdAt)
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
        isControlAvailable = try container.decode(Bool.self, forKey: .isControlAvailable)
        isSubscriptionAvailable = try container.decode(Bool.self, forKey: .isSubscriptionAvailable)
        attachmentSnapshot =
            try container.decodeIfPresent(TerminalSessionAttachmentSnapshot.self, forKey: .attachmentSnapshot) ?? TerminalSessionAttachmentSnapshot()
        rowKind = try container.decodeIfPresent(SpacesDeviceTerminalSessionRowKind.self, forKey: .rowKind) ?? .liveSession
        rowSourceID = try container.decodeIfPresent(String.self, forKey: .rowSourceID)
        hasFinalRender = try container.decodeIfPresent(Bool.self, forKey: .hasFinalRender) ?? false
        foregroundDetectedAgentKind = try container.decodeIfPresent(String.self, forKey: .foregroundDetectedAgentKind)
        bracketedPasteActive = try container.decodeIfPresent(Bool.self, forKey: .bracketedPasteActive) ?? false
        bellAt = try container.decodeIfPresent(String.self, forKey: .bellAt)
    }
}

public struct SpacesDeviceOverviewPayload: Codable, Sendable, Equatable {
    public let projects: [SpacesDeviceProjectSummary]
    public let workspaces: [SpacesDeviceWorkspaceSummary]
    public let sessions: [SpacesDeviceTerminalSessionSummary]
    /// Every terminal session id whose pane and transcript the daemon still retains — the keep-set a
    /// client prunes open panes against. The daemon publishes its own retention rule here (the union of
    /// live interactive sessions and sessions referenced by a `running_processes`, `agent_sessions`, or
    /// `runtime_targets` row, matching `SQLiteStore.terminalSessionIsReferencedByProduct` and the session
    /// garbage collector) so a client never has to re-derive it from the row surfaces. It is a superset
    /// of `sessions`: a session referenced only by a `runtime_targets` row drops out of `sessions` the
    /// moment its shell exits but stays here until that row is removed, keeping its ended pane open for
    /// scrollback until the transcript is actually collectable. Ids are whitespace-trimmed and sorted.
    public let retainedTerminalSessionIDs: [String]
    /// Frozen-core handshake (wire protocol version + restart-impact counts) for the daemon that
    /// produced this overview. Carried inline so a compatible client reads the compatibility verdict
    /// from the same round-trip as the overview, instead of paying a second `daemonStatus` call on
    /// every refresh.
    public let daemonStatus: TerminalServiceDaemonStatus
    /// Workspaces whose teardown this daemon is running right now — the archive work is on its teardown
    /// queue, or queued to start on it, and has not finished. Includes every workspace of a project being
    /// deleted. Ids are whitespace-trimmed and sorted.
    ///
    /// This exists because a client cannot tell the two reasons a workspace is still listed apart on its
    /// own. After a delete whose response was lost, a client probes the overview; seeing the workspace
    /// still there could mean the delete failed, or that a slow user stop script is still running and the
    /// daemon will remove it shortly. Guessing "failed" is the destructive one — the client tells the user
    /// the workspace survived, and the daemon deletes it moments later. Only the daemon knows which is
    /// happening, so it reports it here rather than leaving clients to infer it from timing.
    public let workspaceIDsWithTeardownInFlight: [String]
    /// Every automation configured on the daemon, so a client can render the automations list and derive
    /// per-automation schedule/next-fire details without a second call.
    public let automations: [TerminalServiceAutomationSummary]
    /// The daemon's recent automation runs: all currently-active (queued/running) runs plus the newest
    /// terminal runs (see `SpacesDeviceOverviewBuilder` for the window size), newest first. Recent
    /// failed/timed-out runs are identifiable here so clients can derive alert entries.
    public let automationRuns: [TerminalServiceAutomationRunSummary]
    /// Keys of the alerts the user dismissed on this device (see `SpacesDeviceAlertCandidate.key`), so a
    /// dismissal made on one client hides the alert on every client. Only keys that are still alert
    /// candidates of this overview are published.
    public let dismissedAlertKeys: [String]
    /// Come Back Later flags on rows this overview still lists.
    public let comeBackLaterFlags: [SpacesDeviceComeBackLaterFlag]
    /// Raised by every change to the device's saved prompts. The prompts themselves stay out of the
    /// overview, which goes to every client on every change; a client pulls the list when this goes up.
    public let savedPromptsRevision: Int

    public init(
        projects: [SpacesDeviceProjectSummary] = [], workspaces: [SpacesDeviceWorkspaceSummary], sessions: [SpacesDeviceTerminalSessionSummary],
        retainedTerminalSessionIDs: [String] = [], workspaceIDsWithTeardownInFlight: [String] = [], daemonStatus: TerminalServiceDaemonStatus,
        automations: [TerminalServiceAutomationSummary] = [], automationRuns: [TerminalServiceAutomationRunSummary] = [],
        dismissedAlertKeys: [String] = [], comeBackLaterFlags: [SpacesDeviceComeBackLaterFlag] = [], savedPromptsRevision: Int = 0
    ) {
        self.projects = projects
        self.workspaces = workspaces
        self.sessions = sessions
        self.retainedTerminalSessionIDs = retainedTerminalSessionIDs
        self.workspaceIDsWithTeardownInFlight = workspaceIDsWithTeardownInFlight
        self.daemonStatus = daemonStatus
        self.automations = automations
        self.automationRuns = automationRuns
        self.dismissedAlertKeys = dismissedAlertKeys
        self.comeBackLaterFlags = comeBackLaterFlags
        self.savedPromptsRevision = savedPromptsRevision
    }

    private enum CodingKeys: String, CodingKey {
        case projects
        case workspaces
        case sessions
        case retainedTerminalSessionIDs
        case workspaceIDsWithTeardownInFlight
        case daemonStatus
        case automations
        case automationRuns
        case dismissedAlertKeys
        case comeBackLaterFlags
        case savedPromptsRevision
    }

    /// Custom decode so an overview from a daemon that predates a given field (projects predates
    /// nothing shipped, but automations/automationRuns predate the automations feature) still decodes
    /// successfully. The synthesized initializer requires every key regardless of the memberwise-init
    /// defaults above, so a missing key would fail decoding of the *entire* overview -- workspaces and
    /// sessions included -- rather than just leaving the new field empty.
    ///
    /// `workspaceIDsWithTeardownInFlight` is the exception and is required: an absent list defaulted to
    /// empty would read as "no teardown running", which tells a client a workspace that is still being
    /// torn down is gone or that its delete failed. A daemon that omits it is a version mismatch.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projects = try container.decodeIfPresent([SpacesDeviceProjectSummary].self, forKey: .projects) ?? []
        workspaces = try container.decode([SpacesDeviceWorkspaceSummary].self, forKey: .workspaces)
        sessions = try container.decode([SpacesDeviceTerminalSessionSummary].self, forKey: .sessions)
        retainedTerminalSessionIDs = try container.decodeIfPresent([String].self, forKey: .retainedTerminalSessionIDs) ?? []
        workspaceIDsWithTeardownInFlight = try container.decode([String].self, forKey: .workspaceIDsWithTeardownInFlight)
        daemonStatus = try container.decode(TerminalServiceDaemonStatus.self, forKey: .daemonStatus)
        automations = try container.decodeIfPresent([TerminalServiceAutomationSummary].self, forKey: .automations) ?? []
        automationRuns = try container.decodeIfPresent([TerminalServiceAutomationRunSummary].self, forKey: .automationRuns) ?? []
        dismissedAlertKeys = try container.decodeIfPresent([String].self, forKey: .dismissedAlertKeys) ?? []
        comeBackLaterFlags = try container.decodeIfPresent([SpacesDeviceComeBackLaterFlag].self, forKey: .comeBackLaterFlags) ?? []
        savedPromptsRevision = try container.decode(Int.self, forKey: .savedPromptsRevision)
    }
}

public struct SpacesDeviceWorkspaceCreateOptions: Codable, Sendable, Equatable {
    public let projects: [SpacesDeviceProjectSummary]
    public let selectedProjectID: String?
    public let branchOptions: [String]

    public init(projects: [SpacesDeviceProjectSummary], selectedProjectID: String?, branchOptions: [String]) {
        self.projects = projects
        self.selectedProjectID = selectedProjectID
        self.branchOptions = branchOptions
    }
}

public struct SpacesDeviceProjectPreview: Codable, Sendable, Equatable {
    public let name: String
    public let dir: String
    public let isGitRepo: Bool
    public let defaultBranch: String?
    public let config: SpacesDeviceProjectConfig

    public init(name: String, dir: String, isGitRepo: Bool, defaultBranch: String?, config: SpacesDeviceProjectConfig) {
        self.name = name
        self.dir = dir
        self.isGitRepo = isGitRepo
        self.defaultBranch = defaultBranch
        self.config = config
    }
}

public struct SpacesDeviceDirectorySuggestions: Codable, Sendable, Equatable {
    public let paths: [String]

    public init(paths: [String]) { self.paths = paths }
}

public enum SpacesDeviceTerminalLinkSource: String, Codable, Sendable, Equatable {
    case localFile
    case externalURL
}

public struct SpacesDeviceTerminalLinkMetadata: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let source: SpacesDeviceTerminalLinkSource
    public let originalLink: String
    public let displayName: String
    public let contentType: String?
    public let artifactKind: SpacesDeviceTerminalLinkArtifactKind?
    public let byteCount: Int64?
    public let externalURL: String?

    public init(
        id: String, source: SpacesDeviceTerminalLinkSource, originalLink: String, displayName: String, contentType: String?,
        artifactKind: SpacesDeviceTerminalLinkArtifactKind?, byteCount: Int64?, externalURL: String?
    ) {
        self.id = id
        self.source = source
        self.originalLink = originalLink
        self.displayName = displayName
        self.contentType = contentType
        self.artifactKind = artifactKind
        self.byteCount = byteCount
        self.externalURL = externalURL
    }
}

public struct SpacesDeviceTerminalLinkChunk: Codable, Sendable, Equatable {
    public let linkID: String
    public let offset: Int64
    public let byteCount: Int
    public let isFinal: Bool
    public let base64Data: String

    public init(linkID: String, offset: Int64, byteCount: Int, isFinal: Bool, base64Data: String) {
        self.linkID = linkID
        self.offset = offset
        self.byteCount = byteCount
        self.isFinal = isFinal
        self.base64Data = base64Data
    }
}

public struct SpacesDeviceAPIEmptyPayload: Codable, Sendable, Equatable { public init() {} }

/// The release channel a self-updating daemon follows, set by `setDaemonUpdateChannel`.
public struct SpacesDeviceDaemonUpdateChannelRequest: Codable, Sendable, Equatable {
    public let channel: DaemonUpdateChannel

    public init(channel: DaemonUpdateChannel) { self.channel = channel }
}

public struct SpacesDevicePairRequest: Codable, Sendable, Equatable {
    public let pairingCode: String?
    public let pairingNonce: String?
    /// The redeeming client's `SpacesWireProtocol.version`. The daemon rejects a request whose
    /// version does not match its own before validating the code, so an incompatible client can
    /// never consume the one-time pairing window. Absent (nil) reads as an incompatible client.
    public let clientProtocolVersion: Int?

    public init(pairingCode: String?, pairingNonce: String?, clientProtocolVersion: Int?) {
        self.pairingCode = pairingCode
        self.pairingNonce = pairingNonce
        self.clientProtocolVersion = clientProtocolVersion
    }
}

public struct SpacesDeviceProjectCreateRequest: Codable, Sendable, Equatable {
    public let projectDir: String?
    public let gitURL: String?
    public let config: SpacesDeviceProjectConfig?
    /// Whether a git URL create may replace folders an earlier import of the same repository left behind
    /// (folders no project or workspace owns). Only a client that showed the user those folders at
    /// preview and got a confirmation sends `true`; absent decodes as `false`, so the create refuses.
    public let replaceExistingManagedDirectories: Bool

    public init(projectDir: String?, gitURL: String?, config: SpacesDeviceProjectConfig? = nil, replaceExistingManagedDirectories: Bool = false) {
        self.projectDir = projectDir
        self.gitURL = gitURL
        self.config = config
        self.replaceExistingManagedDirectories = replaceExistingManagedDirectories
    }

    private enum CodingKeys: String, CodingKey {
        case projectDir
        case gitURL
        case config
        case replaceExistingManagedDirectories
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projectDir = try container.decodeIfPresent(String.self, forKey: .projectDir)
        gitURL = try container.decodeIfPresent(String.self, forKey: .gitURL)
        config = try container.decodeIfPresent(SpacesDeviceProjectConfig.self, forKey: .config)
        replaceExistingManagedDirectories = try container.decodeIfPresent(Bool.self, forKey: .replaceExistingManagedDirectories) ?? false
    }
}

/// Request to load a git repository's `spaces.yaml` for the add-project preview. Only the single file
/// is fetched (no clone); the full clone happens later at Create.
public struct SpacesDeviceGitProjectPreviewRequest: Codable, Sendable, Equatable {
    public let gitURL: String

    public init(gitURL: String) { self.gitURL = gitURL }
}

/// A managed project/workspace directory that already exists for a git URL and would be replaced by
/// importing it. Surfaced so the client can confirm replacement before the daemon clones at Create.
public struct SpacesDeviceManagedDirectoryReplacementCandidate: Codable, Sendable, Equatable {
    public let kind: String
    public let path: String

    public init(kind: String, path: String) {
        self.kind = kind
        self.path = path
    }
}

/// Result of `previewGitProject`: the `spaces.yaml`-derived config for populating the add form, plus
/// any managed directories a later Create would replace (so the client can confirm replacement).
public struct SpacesDeviceGitProjectPreview: Codable, Sendable, Equatable {
    public let config: SpacesDeviceProjectConfig?
    public let replacementCandidates: [SpacesDeviceManagedDirectoryReplacementCandidate]
    /// Whether a `spaces.yaml` was found on the repository's default branch. `false` means the config
    /// is empty because the repo has none, letting the add form show a "not found" hint instead.
    public let spacesYAMLFound: Bool

    public init(config: SpacesDeviceProjectConfig?, replacementCandidates: [SpacesDeviceManagedDirectoryReplacementCandidate], spacesYAMLFound: Bool)
    {
        self.config = config
        self.replacementCandidates = replacementCandidates
        self.spacesYAMLFound = spacesYAMLFound
    }
}

public struct SpacesDeviceProjectReference: Codable, Sendable, Equatable {
    public let projectID: String

    public init(projectID: String) { self.projectID = projectID }
}

public struct SpacesDeviceProjectImportRequest: Codable, Sendable, Equatable {
    public let projectID: String
    public let updateAllWorkspaces: Bool

    public init(projectID: String, updateAllWorkspaces: Bool = false) {
        self.projectID = projectID
        self.updateAllWorkspaces = updateAllWorkspaces
    }
}

public struct SpacesDeviceWorkspaceCreateOptionsRequest: Codable, Sendable, Equatable {
    public let projectID: String?

    public init(projectID: String? = nil) { self.projectID = projectID }
}

public struct SpacesDeviceProjectPreviewRequest: Codable, Sendable, Equatable {
    public let dir: String

    public init(dir: String) { self.dir = dir }
}

public struct SpacesDeviceDirectoryListRequest: Codable, Sendable, Equatable {
    public let path: String

    public init(path: String) { self.path = path }
}

public struct SpacesDeviceWorkspaceCreateRequest: Codable, Sendable, Equatable {
    public let projectID: String
    public let branch: String?
    public let baseBranch: String?
    public let directoryName: String?
    public let notes: String?
    public let allowExistingBranchReuse: Bool

    public init(
        projectID: String, branch: String?, baseBranch: String?, directoryName: String?, notes: String? = nil, allowExistingBranchReuse: Bool = false
    ) {
        self.projectID = projectID
        self.branch = branch
        self.baseBranch = baseBranch
        self.directoryName = directoryName
        self.notes = notes
        self.allowExistingBranchReuse = allowExistingBranchReuse
    }

    private enum CodingKeys: String, CodingKey {
        case projectID
        case branch
        case baseBranch
        case directoryName
        case notes
        case allowExistingBranchReuse
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projectID = try container.decode(String.self, forKey: .projectID)
        branch = try container.decodeIfPresent(String.self, forKey: .branch)
        baseBranch = try container.decodeIfPresent(String.self, forKey: .baseBranch)
        directoryName = try container.decodeIfPresent(String.self, forKey: .directoryName)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        allowExistingBranchReuse = try container.decodeIfPresent(Bool.self, forKey: .allowExistingBranchReuse) ?? false
    }
}

public struct SpacesDeviceWorkspaceReference: Codable, Sendable, Equatable {
    public let workspaceID: String

    public init(workspaceID: String) { self.workspaceID = workspaceID }
}

/// Reads one file inside a workspace's checkout, capped at 10 MiB (see
/// `SpacesDeviceAPIServer.terminalPasteImageMaxBytes`, the existing precedent for this cap). `relativePath`
/// is resolved against the workspace directory and must stay inside it after symlink resolution; `..` and
/// symlink escapes are rejected as `.invalidArgument`.
public struct SpacesDeviceWorkspaceFileReadRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let relativePath: String
    /// Immutable old-side tree requested only by inline diff editing; ordinary Editor reads omit it.
    public let comparisonBaseRevision: String?
    public let oldPath: String?
    /// Inline diff editing uses a lexical path and rejects every symbolic-link component, so the
    /// separately rendered patch cannot be read from one file and saved through another.
    public let requiresDirectPath: Bool

    public init(
        workspaceID: String, relativePath: String, comparisonBaseRevision: String? = nil, oldPath: String? = nil, requiresDirectPath: Bool = false
    ) {
        self.workspaceID = workspaceID
        self.relativePath = relativePath
        self.comparisonBaseRevision = comparisonBaseRevision
        self.oldPath = oldPath
        self.requiresDirectPath = requiresDirectPath
    }
}

/// `sha256` is the content's hash so a client can present it back as `expectedSHA256` on a later
/// `workspaceFileWrite`, making that write a compare-and-swap against the exact bytes read here.
public struct SpacesDeviceWorkspaceFileReadResult: Codable, Sendable, Equatable {
    public let base64Data: String
    public let sha256: String
    public let size: Int
    public let isBinaryGuess: Bool
    /// Git-filtered old comparison text only for an inline-diff baseline request.
    public let comparisonOldBase64Data: String?

    public init(base64Data: String, sha256: String, size: Int, isBinaryGuess: Bool, comparisonOldBase64Data: String? = nil) {
        self.base64Data = base64Data
        self.sha256 = sha256
        self.size = size
        self.isBinaryGuess = isBinaryGuess
        self.comparisonOldBase64Data = comparisonOldBase64Data
    }
}

/// Reads a regular file as it existed at one immutable Git object in a workspace repository. `revision`
/// must be a full 40- or 64-hex object id; symbolic and abbreviated refs are intentionally rejected so a
/// caller that received it in diff metadata always reads the same bytes. `relativePath` and `oldPath` are
/// workspace-relative: a path inside a checked-out submodule is resolved in that submodule's own
/// repository, which is the repository `revision` names an object in, so a client never spells the
/// submodule out separately.
public struct SpacesDeviceWorkspaceRevisionFileReadRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let revision: String
    public let relativePath: String
    public let oldPath: String?

    public init(workspaceID: String, revision: String, relativePath: String, oldPath: String? = nil) {
        self.workspaceID = workspaceID
        self.revision = revision
        self.relativePath = relativePath
        self.oldPath = oldPath
    }
}

/// Last Commit inline-edit verification. `worktreeFile` is the exact live baseline whose Git
/// equivalence was checked by this operation, so the browser never has to race a separate file
/// read against the immutable-revision guard. The target blob is checked only for existence and
/// type; it is not transferred. Only the live baseline and Git-filtered comparison old side carry
/// bounded payload bytes.
public struct SpacesDeviceWorkspaceRevisionFileReadResult: Codable, Sendable, Equatable {
    public let worktreeFile: SpacesDeviceWorkspaceFileReadResult
    public let isWorktreeEquivalentToRevision: Bool
    public let comparisonOldBase64Data: String?

    public init(worktreeFile: SpacesDeviceWorkspaceFileReadResult, isWorktreeEquivalentToRevision: Bool, comparisonOldBase64Data: String?) {
        self.worktreeFile = worktreeFile
        self.isWorktreeEquivalentToRevision = isWorktreeEquivalentToRevision
        self.comparisonOldBase64Data = comparisonOldBase64Data
    }
}

/// Lists every path inside a workspace's checkout the user would consider part of the workspace: tracked
/// files plus untracked, non-ignored files, excluding a tracked file that has been deleted on disk (git
/// still tracks it, but there is nothing left to show). Read-only. Powers the Editor pane's file tree and
/// quick-open.
public struct SpacesDeviceWorkspaceFileListRequest: Codable, Sendable, Equatable {
    public let workspaceID: String

    public init(workspaceID: String) { self.workspaceID = workspaceID }
}

/// Result of `workspaceFileList`. `paths` are workspace-relative and sorted ascending, and include the
/// files inside every initialized submodule under their full workspace-relative path. `truncated` is
/// `true` when the workspace has more paths than `SpacesDeviceWorkspaceFileListEngine.maxPaths`, in
/// which case `paths` holds only the first (sorted) slice up to that cap (also `true` when
/// `emptyDirectories` itself hit that cap). `submodules` names every checked-out submodule whose files
/// `paths` covers, sorted by path, nested submodules included under their full path, each with the
/// commit its checkout sits at; a submodule the user never initialized contributes neither paths nor an
/// entry here. `emptyDirectories` are workspace-relative, sorted ascending, with no trailing slash: every
/// directory in the workspace checkout that holds no file in `paths`, so a folder with nothing in it (a
/// folder just created from the Editor) still has a row in the Files tree.
public struct SpacesDeviceWorkspaceFileListResult: Codable, Sendable, Equatable {
    public let paths: [String]
    public let truncated: Bool
    public let submodules: [SpacesDeviceWorkspaceFileListSubmodule]
    public let emptyDirectories: [String]

    public init(paths: [String], truncated: Bool, submodules: [SpacesDeviceWorkspaceFileListSubmodule] = [], emptyDirectories: [String] = []) {
        self.paths = paths
        self.truncated = truncated
        self.submodules = submodules
        self.emptyDirectories = emptyDirectories
    }
}

/// Stable change token for the exact `workspaceFileList` wire contract: same `paths` + `truncated` +
/// `submodules` + `emptyDirectories` means same token, and any membership/truncation change yields a
/// different one. Shared by the daemon's `subscribeWorkspaceFileListSignature` producer and the
/// host-side baseline recorded after a successful `workspaceFileList` pull, so reconnect dedupe compares
/// identical logic on both sides.
public enum SpacesDeviceWorkspaceFileListSignature {
    public static func value(for result: SpacesDeviceWorkspaceFileListResult) -> String {
        var data = Data()
        data.append(result.truncated ? 0x01 : 0x00)
        for path in result.paths {
            // Length-prefix each UTF-8 payload so a legal filename containing newlines cannot collide
            // with a different membership shape when serialized for hashing.
            let utf8 = Data(path.utf8)
            var length = UInt64(utf8.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(utf8)
        }
        // A submodule that becomes (or stops being) initialized while listing no openable files of its own
        // changes `submodules` without changing `paths`, and a checkout moved to another commit with the
        // same file set changes only the commit, while the tree labels the folder with it. Both belong in
        // the token. The separator keeps a submodule's path from colliding with a file path of the same
        // bytes.
        data.append(0x00)
        for submodule in result.submodules {
            for field in [submodule.path, submodule.commit] {
                let utf8 = Data(field.utf8)
                var length = UInt64(utf8.count).bigEndian
                withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
                data.append(utf8)
            }
        }
        // A created or removed empty directory changes neither `paths` nor `submodules`, so it needs its
        // own separator and fold-in to still change the token.
        data.append(0x00)
        for directory in result.emptyDirectories {
            let utf8 = Data(directory.utf8)
            var length = UInt64(utf8.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(utf8)
        }
        return TerminalServiceSHA256.hexDigest(data)
    }
}

/// Lists a workspace's local branches and recent commit history, for the diff scope picker's ref-search
/// dialog (the web app resolves the user's typed text against these lists instead of round-tripping every
/// keystroke to the daemon). Read-only, local-only: no network call is made, so this never reflects a
/// remote's branches the workspace hasn't fetched.
public struct SpacesDeviceWorkspaceRefListRequest: Codable, Sendable, Equatable {
    public let workspaceID: String

    public init(workspaceID: String) { self.workspaceID = workspaceID }
}

/// One commit in a `workspaceRefList` result's `commits` list. `sha` is the full (not abbreviated) commit
/// hash, so it can be sent back as `SpacesDeviceWorkspaceDiffRequest.refName` unambiguously.
public struct SpacesDeviceWorkspaceRefListCommit: Codable, Sendable, Equatable {
    public let sha: String
    public let subject: String

    public init(sha: String, subject: String) {
        self.sha = sha
        self.subject = subject
    }
}

/// Result of `workspaceRefList`. `branches` are resolvable branch names: local branches (`refs/heads`)
/// under their own short name, and remote branches (`refs/remotes/origin`, minus the synthetic
/// `origin/HEAD`) under their full `origin/<name>` short name — a local `foo` and `origin/foo` are
/// distinct refs and both appear when both exist. The combined list is deduped and sorted, capped at
/// `SpacesDeviceWorkspaceRefListEngine.maxBranches` with `branchesTruncated` when there are more.
/// `commits` are `HEAD`'s ancestry, most recent first, capped at
/// `SpacesDeviceWorkspaceRefListEngine.maxCommits` with `commitsTruncated` when there are more. A non-git
/// workspace, or one with an unborn `HEAD`, returns both lists empty with both truncation flags `false`.
public struct SpacesDeviceWorkspaceRefListResult: Codable, Sendable, Equatable {
    public let branches: [String]
    public let branchesTruncated: Bool
    public let commits: [SpacesDeviceWorkspaceRefListCommit]
    public let commitsTruncated: Bool

    public init(branches: [String], branchesTruncated: Bool, commits: [SpacesDeviceWorkspaceRefListCommit], commitsTruncated: Bool) {
        self.branches = branches
        self.branchesTruncated = branchesTruncated
        self.commits = commits
        self.commitsTruncated = commitsTruncated
    }
}

/// What a `workspaceFileWrite` is for. One value decides both facts the daemon needs about a write that
/// its `expectedSHA256` alone cannot express: how the path resolves, and whether the write may land on a
/// file that already exists.
public enum SpacesDeviceWorkspaceFileWritePurpose: String, Codable, Sendable, Equatable {
    /// Saving the buffer the Editor already opened, through the same contained-symlink resolution that
    /// opened it (`SpacesDeviceWorkspacePathResolver.resolveContainedPath`). Compare-and-swap against
    /// `expectedSHA256` decides whether it lands.
    case editor
    /// Saving an inline diff edit. Resolves the path directly, refusing any symbolic-link component: the
    /// save must update exactly the file the displayed patch names, never a link's target elsewhere.
    case inlineDiff
    /// Creating the file the Files tree's New file names. Resolves the path directly like `inlineDiff`,
    /// and is a strict create: an existing path is refused as a conflict rather than compared, written,
    /// or reported as an already-landed write. "New file" that quietly adopts a file already there (an
    /// empty one is byte-identical to what this write sends) would report a creation that never
    /// happened and open someone else's file.
    case createFile
}

/// Compare-and-swap write to one file inside a workspace's checkout. `expectedSHA256` is the hash of the
/// disk content the client last read (from `workspaceFileRead`); `nil` asserts the file must not exist yet
/// (create). When the disk content does not match `expectedSHA256`, the daemon does not write — it reports
/// the current disk content in the `SpacesDeviceWorkspaceFileWriteResult` conflict shape (not a transport
/// error) so the client can run its own three-way merge and retry. This is the only write path: there is no
/// force-overwrite option.
public struct SpacesDeviceWorkspaceFileWriteRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let relativePath: String
    public let base64Data: String
    public let expectedSHA256: String?
    /// See `SpacesDeviceWorkspaceFileWritePurpose`.
    public let purpose: SpacesDeviceWorkspaceFileWritePurpose

    public init(
        workspaceID: String, relativePath: String, base64Data: String, expectedSHA256: String? = nil,
        purpose: SpacesDeviceWorkspaceFileWritePurpose = .editor
    ) {
        self.workspaceID = workspaceID
        self.relativePath = relativePath
        self.base64Data = base64Data
        self.expectedSHA256 = expectedSHA256
        self.purpose = purpose
    }
}

/// Creates an empty directory inside a workspace's checkout. Bounded to the workspace: `relativePath`
/// must resolve inside the checkout, following no symlink component. Refused when anything already
/// exists at the resolved path; this command never overwrites an existing path.
public struct SpacesDeviceWorkspaceFileCreateDirectoryRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let relativePath: String

    public init(workspaceID: String, relativePath: String) {
        self.workspaceID = workspaceID
        self.relativePath = relativePath
    }
}

/// Renames or moves one file or directory inside a workspace's checkout to `destinationRelativePath`
/// (the same command serves both: a rename changes only the last path component, a move changes an
/// ancestor). Both paths are bounded to the workspace, following no symlink component. Refused when
/// `destinationRelativePath` already names something; this command never overwrites an existing path.
public struct SpacesDeviceWorkspaceFileRenameRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let relativePath: String
    public let destinationRelativePath: String

    public init(workspaceID: String, relativePath: String, destinationRelativePath: String) {
        self.workspaceID = workspaceID
        self.relativePath = relativePath
        self.destinationRelativePath = destinationRelativePath
    }
}

/// Deletes one file or directory (with everything under it) inside a workspace's checkout. Bounded to
/// the workspace: `relativePath` must resolve inside the checkout, following no symlink component.
public struct SpacesDeviceWorkspaceFileDeleteRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let relativePath: String

    public init(workspaceID: String, relativePath: String) {
        self.workspaceID = workspaceID
        self.relativePath = relativePath
    }
}

/// Result of `workspaceFileWrite`. `didWrite` is `true` on a successful compare-and-swap, with `sha256`
/// carrying the newly written content's hash. `didWrite` is `false` on a CAS conflict: the write did not
/// happen, and `currentBase64Data`/`currentSHA256` carry the disk content the client's `expectedSHA256`
/// didn't match, so it can merge and retry without a second round trip to re-read the file.
public struct SpacesDeviceWorkspaceFileWriteResult: Codable, Sendable, Equatable {
    public let didWrite: Bool
    public let sha256: String?
    public let currentBase64Data: String?
    public let currentSHA256: String?

    public init(didWrite: Bool, sha256: String? = nil, currentBase64Data: String? = nil, currentSHA256: String? = nil) {
        self.didWrite = didWrite
        self.sha256 = sha256
        self.currentBase64Data = currentBase64Data
        self.currentSHA256 = currentSHA256
    }
}

/// Selects what `workspaceDiffManifestChunk` enumerates and its subsequent `workspaceDiffFileChunk` calls compare.
/// `refName == nil, lastCommit == false` diffs uncommitted changes
/// against `HEAD` (tracked edits plus untracked files synthesized as add-diffs). A non-nil `refName` diffs
/// the merge-base of `refName` and `HEAD` against the working tree, so it also includes uncommitted changes:
/// reviewing an agent's work against a base branch means "everything since it diverged, including what it
/// hasn't committed yet." `lastCommit == true` diffs `HEAD`'s parent against `HEAD` — committed changes
/// only, with no working-tree or untracked involvement at all — and is mutually exclusive with `refName`
/// (both set is `.invalidArgument`). The daemon takes only the explicit ref the client sends — it never
/// invents a base branch; the client resolves "base branch" from `SpacesDeviceWorkspaceSummary.baseBranch`
/// and omits that preset from its UI when the workspace has none.
public struct SpacesDeviceWorkspaceDiffRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let refName: String?
    public let lastCommit: Bool

    public init(workspaceID: String, refName: String? = nil, lastCommit: Bool = false) {
        self.workspaceID = workspaceID
        self.refName = refName
        self.lastCommit = lastCommit
    }

    private enum CodingKeys: String, CodingKey { case workspaceID, refName, lastCommit }

    /// Custom decode so an encoder that omits a `false` field (rather than sending it explicitly) still
    /// decodes correctly: absent `lastCommit` decodes as `false`, matching `init`'s default.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        refName = try container.decodeIfPresent(String.self, forKey: .refName)
        lastCommit = try container.decodeIfPresent(Bool.self, forKey: .lastCommit) ?? false
    }
}

public enum SpacesDeviceWorkspaceDiffFileStatus: String, Codable, Sendable, Equatable {
    case added
    case modified
    case deleted
    case renamed
    case untracked
}

/// Metadata discovered while producing one file's patch. The patch body itself crosses the Device API in
/// bounded binary ranges, so this value never embeds patch text or exposes a size-cap/truncation state.
public struct SpacesDeviceWorkspaceDiffFileMetadata: Codable, Sendable, Equatable {
    public let path: String
    public let oldPath: String?
    public let status: SpacesDeviceWorkspaceDiffFileStatus
    public let isBinary: Bool
    public let oldSHA: String?
    public let newSHA: String?
    /// The immutable target revision that owns `path`, when this file came from a tracked revision-to-revision diff.
    /// A client can use it to read the post-change file without consulting the mutable working tree.
    public let targetRevision: String?
    /// Set instead of a text patch when `path` is a submodule pointer (a gitlink, not file content), see
    /// `SpacesDeviceWorkspaceDiffSubmoduleChange`. Mirrors `isBinary`: mutually exclusive with a streamed
    /// patch body.
    public let submodule: SpacesDeviceWorkspaceDiffSubmoduleChange?
    /// The workspace-relative path of the submodule that owns this file, when it lives inside one; nil for
    /// a file the workspace's own repository tracks, and nil on a submodule's own pointer row (that row
    /// belongs to the repository above it). `targetRevision`, `oldSHA`/`newSHA`, and `comparisonBaseRevision`
    /// are then object ids in that submodule's repository. A client passes them back with the file's
    /// workspace-relative path exactly as it does for a top-level file: the daemon works out which
    /// repository owns the path. This field is what the change tree nests rows by, nothing more.
    public let submodulePath: String?

    public init(
        path: String, oldPath: String? = nil, status: SpacesDeviceWorkspaceDiffFileStatus, isBinary: Bool = false, oldSHA: String? = nil,
        newSHA: String? = nil, targetRevision: String? = nil, submodule: SpacesDeviceWorkspaceDiffSubmoduleChange? = nil, submodulePath: String? = nil
    ) {
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.isBinary = isBinary
        self.oldSHA = oldSHA
        self.newSHA = newSHA
        self.targetRevision = targetRevision
        self.submodule = submodule
        self.submodulePath = submodulePath
    }
}

/// A changed file's stable identity, sent before its patch so an Editor can populate its change tree
/// immediately and schedule individual patch fetches in viewport order.
public struct SpacesDeviceWorkspaceDiffManifestFile: Codable, Sendable, Equatable {
    public let path: String
    public let oldPath: String?
    public let status: SpacesDeviceWorkspaceDiffFileStatus
    /// Immutable old-side tree for on-demand Git-filtered inline-edit hydration.
    public let comparisonBaseRevision: String?
    /// True when `path` is a submodule pointer (a gitlink, not file content), so the client can render it
    /// as a read-only submodule summary from the manifest alone, before its metadata-only patch chunk
    /// arrives.
    public let isSubmodule: Bool
    /// The workspace-relative path of the submodule that owns this file, when it lives inside one; nil for
    /// a file the workspace's own repository tracks, and nil on a submodule's own pointer row. A submodule's
    /// entries follow its pointer row in manifest order, so a client can render the pointer row first and
    /// nest everything carrying this path beneath it. See `SpacesDeviceWorkspaceDiffFileMetadata.submodulePath`
    /// for what it means for reading revisions.
    public let submodulePath: String?

    public init(
        path: String, oldPath: String? = nil, status: SpacesDeviceWorkspaceDiffFileStatus, comparisonBaseRevision: String? = nil,
        isSubmodule: Bool = false, submodulePath: String? = nil
    ) {
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.comparisonBaseRevision = comparisonBaseRevision
        self.isSubmodule = isSubmodule
        self.submodulePath = submodulePath
    }

    private enum CodingKeys: String, CodingKey { case path, oldPath, status, comparisonBaseRevision, isSubmodule, submodulePath }

    /// Custom decode so an older-shaped chunk that omits `isSubmodule` (rather than sending it explicitly)
    /// still decodes correctly: absent `isSubmodule` decodes as `false`, matching `init`'s default. Encode
    /// stays the compiler-synthesized `Encodable` (always emits the field); only decode needs to be
    /// tolerant.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        oldPath = try container.decodeIfPresent(String.self, forKey: .oldPath)
        status = try container.decode(SpacesDeviceWorkspaceDiffFileStatus.self, forKey: .status)
        comparisonBaseRevision = try container.decodeIfPresent(String.self, forKey: .comparisonBaseRevision)
        isSubmodule = try container.decodeIfPresent(Bool.self, forKey: .isSubmodule) ?? false
        submodulePath = try container.decodeIfPresent(String.self, forKey: .submodulePath)
    }
}

/// Requests one bounded, metadata-first manifest chunk. The initial `fileIndex == 0` request omits
/// `manifestID` and creates a daemon-held enumeration; every later cursor request names that same plan.
public struct SpacesDeviceWorkspaceDiffManifestChunkRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let refName: String?
    public let lastCommit: Bool
    public let manifestID: String?
    public let fileIndex: Int

    public init(workspaceID: String, refName: String? = nil, lastCommit: Bool = false, manifestID: String? = nil, fileIndex: Int) {
        self.workspaceID = workspaceID
        self.refName = refName
        self.lastCommit = lastCommit
        self.manifestID = manifestID
        self.fileIndex = fileIndex
    }

    private enum CodingKeys: String, CodingKey { case workspaceID, refName, lastCommit, manifestID, fileIndex }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        refName = try container.decodeIfPresent(String.self, forKey: .refName)
        lastCommit = try container.decodeIfPresent(Bool.self, forKey: .lastCommit) ?? false
        manifestID = try container.decodeIfPresent(String.self, forKey: .manifestID)
        fileIndex = try container.decode(Int.self, forKey: .fileIndex)
    }
}

/// One bounded metadata chunk. `fileIndex` is a semantic file cursor, not a serialized-byte offset; the
/// daemon measures the complete encoded response against its 4 MiB cap before returning it.
public struct SpacesDeviceWorkspaceDiffManifestChunkResult: Codable, Sendable, Equatable {
    public let manifestID: String
    public let scopeSignature: String
    public let files: [SpacesDeviceWorkspaceDiffManifestFile]
    public let nextFileIndex: Int?

    public init(manifestID: String, scopeSignature: String, files: [SpacesDeviceWorkspaceDiffManifestFile], nextFileIndex: Int? = nil) {
        self.manifestID = manifestID
        self.scopeSignature = scopeSignature
        self.files = files
        self.nextFileIndex = nextFileIndex
    }
}

/// Requests one bounded byte range of a patch. Offset zero creates an opaque, daemon-owned transfer and
/// returns its `transferID`; every later range (and an explicit cancellation) names that transfer. This
/// prevents two panes or refresh generations reading the same path from replacing each other's immutable
/// patch snapshot. The scope fields deliberately mirror `SpacesDeviceWorkspaceDiffRequest`; the response
/// carries the snapshot signature and file metadata so a client generation can reconcile ordinary worktree
/// churn without the daemon rejecting every later range.
public struct SpacesDeviceWorkspaceDiffFileChunkRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let refName: String?
    public let lastCommit: Bool
    /// Opaque id returned by `workspaceDiffManifestChunk`; every file range must name the manifest whose plan
    /// contains the requested path.
    public let manifestID: String
    public let relativePath: String
    public let byteOffset: Int
    /// Nil only for the initial zero-offset request. A subsequent request must echo the opaque id returned
    /// by that request; the daemon rejects ids that do not belong to this workspace/scope/path.
    public let transferID: String?
    /// Releases a transfer without reading another range. EOF keeps its final range briefly replayable;
    /// the next file, explicit release, or the daemon's short TTL removes it.
    public let cancel: Bool

    public init(
        workspaceID: String, refName: String? = nil, lastCommit: Bool = false, manifestID: String, relativePath: String, byteOffset: Int,
        transferID: String? = nil, cancel: Bool = false
    ) {
        self.workspaceID = workspaceID
        self.refName = refName
        self.lastCommit = lastCommit
        self.manifestID = manifestID
        self.relativePath = relativePath
        self.byteOffset = byteOffset
        self.transferID = transferID
        self.cancel = cancel
    }

    private enum CodingKeys: String, CodingKey { case workspaceID, refName, lastCommit, manifestID, relativePath, byteOffset, transferID, cancel }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        refName = try container.decodeIfPresent(String.self, forKey: .refName)
        lastCommit = try container.decodeIfPresent(Bool.self, forKey: .lastCommit) ?? false
        manifestID = try container.decode(String.self, forKey: .manifestID)
        relativePath = try container.decode(String.self, forKey: .relativePath)
        byteOffset = try container.decode(Int.self, forKey: .byteOffset)
        transferID = try container.decodeIfPresent(String.self, forKey: .transferID)
        cancel = try container.decodeIfPresent(Bool.self, forKey: .cancel) ?? false
    }
}

/// Explicitly releases one daemon-held diff manifest plan and every patch transfer descended
/// from it. A client sends this when its streaming generation is superseded or complete; daemon TTL
/// cleanup covers an abandoned client.
public struct SpacesDeviceWorkspaceDiffManifestReleaseRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let refName: String?
    public let lastCommit: Bool
    public let manifestID: String

    public init(workspaceID: String, refName: String? = nil, lastCommit: Bool = false, manifestID: String) {
        self.workspaceID = workspaceID
        self.refName = refName
        self.lastCommit = lastCommit
        self.manifestID = manifestID
    }

    private enum CodingKeys: String, CodingKey { case workspaceID, refName, lastCommit, manifestID }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        refName = try container.decodeIfPresent(String.self, forKey: .refName)
        lastCommit = try container.decodeIfPresent(Bool.self, forKey: .lastCommit) ?? false
        manifestID = try container.decode(String.self, forKey: .manifestID)
    }
}

/// One bounded raw-patch range. `patchBase64Data` is raw git stdout rather than a lossy string so a
/// client can decode UTF-8 across chunk boundaries. A non-nil `nextByteOffset` asks it to request the
/// next range with `transferID`; the daemon never streams a whole generated patch into one response.
public struct SpacesDeviceWorkspaceDiffFileChunkResult: Codable, Sendable, Equatable {
    public let scopeSignature: String
    public let file: SpacesDeviceWorkspaceDiffFileMetadata
    /// Non-nil when more ranges remain. The client treats it as opaque and returns it unchanged on each
    /// later request; the id is absent for binary/empty patches that complete in the initial response.
    public let transferID: String?
    public let patchBase64Data: String?
    public let nextByteOffset: Int?

    public init(
        scopeSignature: String, file: SpacesDeviceWorkspaceDiffFileMetadata, transferID: String? = nil, patchBase64Data: String? = nil,
        nextByteOffset: Int? = nil
    ) {
        self.scopeSignature = scopeSignature
        self.file = file
        self.transferID = transferID
        self.patchBase64Data = patchBase64Data
        self.nextByteOffset = nextByteOffset
    }
}

/// One frame of the `subscribeWorkspaceDiffSignature` stream: notify-then-pull. The daemon pushes this
/// whenever a workspace/ref scope's `scopeSignature` changes (polled every 2s while subscribed; see
/// `SpacesDeviceAPIServer` for why polling rather than filesystem watching), and the client re-issues
/// `workspaceDiffManifestChunk` for its active scope when it sees a new signature. Patch content is fetched
/// separately in bounded file chunks, so this stream carries only the small signature.
///
/// Also broadcast unconditionally (with an unchanged `scopeSignature`) roughly every 20s: this is the
/// disconnect-detection mechanism for a Linux relay blocked reading a quiet per-scope producer socket (see
/// `WorkspaceDiffSignatureSubscription`), not a convenience for the client. A client compares
/// `scopeSignature` against the last one it acted on and ignores a repeat.
///
/// `refName`/`lastCommit` mirror the subscribe request's scope (both false/nil for the uncommitted-changes
/// scope) so a client multiplexing more than one `subscribeWorkspaceDiffSignature` stream for the same
/// workspace can route an incoming frame to the right one.
public struct SpacesDeviceWorkspaceDiffSignatureFrame: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let refName: String?
    public let lastCommit: Bool
    public let scopeSignature: String
    /// Set when this workspace's `WorkspaceWatch` could not start (or a retried start still fails): live
    /// refresh is off, and every frame this subscription sends carries the same error text until a
    /// re-subscription retries the watch. `nil` while healthy.
    public let liveRefreshError: String?

    public init(workspaceID: String, refName: String? = nil, lastCommit: Bool = false, scopeSignature: String, liveRefreshError: String? = nil) {
        self.workspaceID = workspaceID
        self.refName = refName
        self.lastCommit = lastCommit
        self.scopeSignature = scopeSignature
        self.liveRefreshError = liveRefreshError
    }

    private enum CodingKeys: String, CodingKey { case workspaceID, refName, lastCommit, scopeSignature, liveRefreshError }

    /// Mirrors `SpacesDeviceWorkspaceDiffRequest`'s custom decode: absent `lastCommit` decodes as `false`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        refName = try container.decodeIfPresent(String.self, forKey: .refName)
        lastCommit = try container.decodeIfPresent(Bool.self, forKey: .lastCommit) ?? false
        scopeSignature = try container.decode(String.self, forKey: .scopeSignature)
        liveRefreshError = try container.decodeIfPresent(String.self, forKey: .liveRefreshError)
    }
}

/// Identifies one `subscribeWorkspaceFileSignature` request's target: a single workspace-relative path
/// within one workspace.
public struct SpacesDeviceWorkspaceFileSignatureRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let path: String

    public init(workspaceID: String, path: String) {
        self.workspaceID = workspaceID
        self.path = path
    }
}

/// Identifies one `subscribeWorkspaceFileListSignature` request's target: a single workspace's full
/// `workspaceFileList` contract, with no diff-scope or per-file qualifier.
public struct SpacesDeviceWorkspaceFileListSignatureRequest: Codable, Sendable, Equatable {
    public let workspaceID: String

    public init(workspaceID: String) { self.workspaceID = workspaceID }
}

/// One frame of the `subscribeWorkspaceFileListSignature` stream: notify-then-pull. The daemon pushes
/// this whenever the exact `workspaceFileList` result changes for the workspace, and the client
/// re-issues `workspaceFileList` rather than trusting any listing payload carried on the frame.
public struct SpacesDeviceWorkspaceFileListSignatureFrame: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let fileListSignature: String
    /// See `SpacesDeviceWorkspaceDiffSignatureFrame.liveRefreshError`'s doc comment; the same contract,
    /// for the Files list's own `WorkspaceWatch` subscription.
    public let liveRefreshError: String?

    public init(workspaceID: String, fileListSignature: String, liveRefreshError: String? = nil) {
        self.workspaceID = workspaceID
        self.fileListSignature = fileListSignature
        self.liveRefreshError = liveRefreshError
    }
}

/// `sha256` is nil iff `missing` is true — the file does not currently exist at `path`. Otherwise `sha256`
/// is usually the same hash `workspaceFileRead`/`workspaceFileWrite` traffic in, so the web side can
/// compare it directly against its own CAS baseline without any translation — except when the file exists
/// but is over the daemon's 10 MiB read cap, in which case `sha256` carries a stable non-hash sentinel
/// (`"oversized"`) rather than a content hash. No client needs to special-case that value: the web side
/// treats every frame as a content-free "go look" signal (`EditorView.subscribeToFileSignature`), and the
/// Swift host only ever compares values for change-detection dedupe, so the sentinel simply never matches
/// any real CAS baseline — correctly, since the content is not readable at that size.
public struct SpacesDeviceWorkspaceFileSignatureFrame: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let path: String
    public let sha256: String?
    public let missing: Bool

    public init(workspaceID: String, path: String, sha256: String?, missing: Bool) {
        self.workspaceID = workspaceID
        self.path = path
        self.sha256 = sha256
        self.missing = missing
    }
}

/// Which side of a diff a review comment is anchored to, mirroring `workspacecore`'s
/// `WorkspaceReviewCommentSide` without a cross-module dependency (the Device API wire types stand alone
/// from the daemon's storage types, same as every other command's payload in this file).
public enum SpacesDeviceReviewCommentSide: String, Codable, Sendable, Equatable {
    case old
    case new
}

/// One review-comment draft on the wire. Sent-and-archived comments are never returned to a client — v1
/// has no archive-browsing UI (see docs/spec.md) — so unlike the store's record this carries no `sentAt`.
/// Carries no `updatedAt` either: nothing in the code pane UI displays it, and the one thing it used to
/// back — the send endpoint's concurrency check — reads `revision` instead (see
/// `SpacesDeviceReviewCommentSendEntry`), so keeping a wire-level `updatedAt` around would just be unused
/// surface. The store's own `WorkspaceReviewCommentRecord.updatedAt` still exists for
/// display/debugging; it simply isn't echoed to clients.
public struct SpacesDeviceReviewComment: Codable, Sendable, Equatable {
    public let id: String
    public let filePath: String
    public let side: SpacesDeviceReviewCommentSide
    public let lineNumber: Int
    public let lineText: String
    public let body: String
    public let createdAt: String
    public let revision: Int

    public init(
        id: String, filePath: String, side: SpacesDeviceReviewCommentSide, lineNumber: Int, lineText: String, body: String, createdAt: String,
        revision: Int
    ) {
        self.id = id
        self.filePath = filePath
        self.side = side
        self.lineNumber = lineNumber
        self.lineText = lineText
        self.body = body
        self.createdAt = createdAt
        self.revision = revision
    }
}

public struct SpacesDeviceWorkspaceReviewCommentListRequest: Codable, Sendable, Equatable {
    public let workspaceID: String

    public init(workspaceID: String) { self.workspaceID = workspaceID }
}

public struct SpacesDeviceWorkspaceReviewCommentListResult: Codable, Sendable, Equatable {
    public let comments: [SpacesDeviceReviewComment]

    public init(comments: [SpacesDeviceReviewComment]) { self.comments = comments }
}

/// Creates a draft when `id` is nil (the server mints a UUID) or updates an existing draft's body/anchor
/// when `id` names one. The device-API layer rejects an `id` that already belongs to an archived
/// (sent) comment, so this can never resurrect one as a draft.
///
/// Accepted risk (round-12): unlike `SpacesDeviceWorkspaceReviewCommentsSendRequest`'s per-comment
/// revision CAS, this request carries no revision token, so two panes upserting the SAME draft
/// concurrently resolve last-write-wins on whichever blur-persist lands last. The revision token guards
/// `reviewCommentsSend` only. Deliberate: a single user editing the same draft in two panes at once is a
/// rare edge case, last-write-wins is conventional draft semantics, and a CAS here would need a
/// conflict-merge UX (what does a pane do with a rejected blur?) disproportionate to the risk.
public struct SpacesDeviceWorkspaceReviewCommentUpsertRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let id: String?
    public let filePath: String
    public let side: SpacesDeviceReviewCommentSide
    public let lineNumber: Int
    public let lineText: String
    public let body: String

    public init(
        workspaceID: String, id: String? = nil, filePath: String, side: SpacesDeviceReviewCommentSide, lineNumber: Int, lineText: String, body: String
    ) {
        self.workspaceID = workspaceID
        self.id = id
        self.filePath = filePath
        self.side = side
        self.lineNumber = lineNumber
        self.lineText = lineText
        self.body = body
    }
}

public struct SpacesDeviceWorkspaceReviewCommentUpsertResult: Codable, Sendable, Equatable {
    public let comment: SpacesDeviceReviewComment

    public init(comment: SpacesDeviceReviewComment) { self.comment = comment }
}

public struct SpacesDeviceWorkspaceReviewCommentDeleteRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let id: String

    public init(workspaceID: String, id: String) {
        self.workspaceID = workspaceID
        self.id = id
    }
}

/// One review comment named in a send request: its id plus the `revision` the caller last saw for it.
/// The server compares this against the draft's current `revision` before sending anything — see
/// `SpacesDeviceWorkspaceReviewCommentsSendRequest`'s doc comment — so a client that read a draft, let
/// it go stale (another edit landed, from this client or another surface), and then sent it without
/// re-reading first is told so instead of silently sending outdated text. `revision` (not `updatedAt`) is
/// the token because `updatedAt` has whole-second resolution: two edits inside the same second would
/// leave it unchanged and let a stale send through undetected, while `revision` increments on every edit.
public struct SpacesDeviceReviewCommentSendEntry: Codable, Sendable, Equatable {
    public let id: String
    public let revision: Int

    public init(id: String, revision: Int) {
        self.id = id
        self.revision = revision
    }
}

/// Writes `text` to `sessionID`'s terminal input, then — only once that write succeeds — archives every
/// comment in `comments` whose current `revision` still matches the entry's echoed `revision`. See
/// `SpacesDeviceAPIServer.handleWorkspaceReviewCommentsSendRequest` for why this is one endpoint rather
/// than a client-side send-then-archive: the ordering guarantee is that a comment is never archived
/// unless the text carrying it was actually sent, not the reverse (a sent comment can still fail to
/// archive if the daemon crashes between the write and `markReviewCommentsSent`, an accepted low-impact
/// gap — see docs/implementation.md). `text` is pre-formatted by the caller (prompt formatting is a
/// web-app UX concern, not a daemon one). `comments` must be non-empty; every id must be a draft
/// belonging to `workspaceID` with a matching `revision`, or the request is rejected before anything is
/// sent.
public struct SpacesDeviceWorkspaceReviewCommentsSendRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let sessionID: String
    public let text: String
    public let comments: [SpacesDeviceReviewCommentSendEntry]

    public init(workspaceID: String, sessionID: String, text: String, comments: [SpacesDeviceReviewCommentSendEntry]) {
        self.workspaceID = workspaceID
        self.sessionID = sessionID
        self.text = text
        self.comments = comments
    }
}

public struct SpacesDeviceWorkspaceLifecycleRequest: Codable, Sendable, Equatable {
    public let workspaceID: String

    public init(workspaceID: String) { self.workspaceID = workspaceID }
}

public struct SpacesDeviceWorkspaceArchiveRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let deleteLocalBranch: Bool
    public let deleteRemoteBranch: Bool

    public init(workspaceID: String, deleteLocalBranch: Bool = false, deleteRemoteBranch: Bool = false) {
        self.workspaceID = workspaceID
        self.deleteLocalBranch = deleteLocalBranch
        self.deleteRemoteBranch = deleteRemoteBranch
    }
}

public struct SpacesDeviceProjectConfigUpdateRequest: Codable, Sendable, Equatable {
    public let projectID: String
    public let config: SpacesDeviceProjectConfig
    public let updateAllWorkspaces: Bool

    public init(projectID: String, config: SpacesDeviceProjectConfig, updateAllWorkspaces: Bool = false) {
        self.projectID = projectID
        self.config = config
        self.updateAllWorkspaces = updateAllWorkspaces
    }
}

public struct SpacesDeviceWorkspaceConfigUpdateRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let config: SpacesDeviceWorkspaceConfig

    public init(workspaceID: String, config: SpacesDeviceWorkspaceConfig) {
        self.workspaceID = workspaceID
        self.config = config
    }
}

/// Daemon-owned project state that is not part of the project's configuration surface. Carries the
/// same `updates*` gate as the workspace metadata request so a client can move one field without
/// having to restate the others.
public struct SpacesDeviceProjectMetadataUpdateRequest: Codable, Sendable, Equatable {
    public let projectID: String
    public let isHidden: Bool?
    public let updatesHidden: Bool

    public init(projectID: String, isHidden: Bool? = nil, updatesHidden: Bool = false) {
        self.projectID = projectID
        self.isHidden = isHidden
        self.updatesHidden = updatesHidden
    }

    private enum CodingKeys: String, CodingKey {
        case projectID
        case isHidden
        case updatesHidden
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        projectID = try container.decode(String.self, forKey: .projectID)
        isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden)
        updatesHidden = try container.decodeIfPresent(Bool.self, forKey: .updatesHidden) ?? false
    }
}

public struct SpacesDeviceWorkspaceMetadataUpdateRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let branch: String?
    public let notes: String?
    public let isHidden: Bool?
    public let updatesBranch: Bool
    public let updatesNotes: Bool
    public let updatesHidden: Bool

    public init(
        workspaceID: String, branch: String? = nil, notes: String? = nil, updatesBranch: Bool = false, updatesNotes: Bool = false,
        isHidden: Bool? = nil, updatesHidden: Bool = false
    ) {
        self.workspaceID = workspaceID
        self.branch = branch
        self.notes = notes
        self.isHidden = isHidden
        self.updatesBranch = updatesBranch
        self.updatesNotes = updatesNotes
        self.updatesHidden = updatesHidden
    }

    private enum CodingKeys: String, CodingKey {
        case workspaceID
        case branch
        case notes
        case isHidden
        case updatesBranch
        case updatesNotes
        case updatesHidden
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        branch = try container.decodeIfPresent(String.self, forKey: .branch)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden)
        updatesBranch = try container.decodeIfPresent(Bool.self, forKey: .updatesBranch) ?? false
        updatesNotes = try container.decodeIfPresent(Bool.self, forKey: .updatesNotes) ?? false
        updatesHidden = try container.decodeIfPresent(Bool.self, forKey: .updatesHidden) ?? false
    }
}

/// Addresses one terminal session inside a workspace. Shared by the unconditional stop
/// (`stopWorkspaceTerminal`, the sidebar's explicit Stop) and the conditional one
/// (`stopWorkspaceTerminalIfBareShell`, a closed owner pane), which differ only in the decision the
/// daemon makes, not in what they name.
public struct SpacesDeviceWorkspaceTerminalRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let sessionID: String

    public init(workspaceID: String, sessionID: String) {
        self.workspaceID = workspaceID
        self.sessionID = sessionID
    }
}

public struct SpacesDeviceTerminalSessionRenameRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let sessionID: String
    /// The session's new name. An empty (or whitespace-only) title clears the rename rather than
    /// setting one, restoring the name the session was launched under — the only way back from a
    /// rename, and the reason this command never rejects an empty title.
    public let title: String

    public init(workspaceID: String, sessionID: String, title: String) {
        self.workspaceID = workspaceID
        self.sessionID = sessionID
        self.title = title
    }
}

public struct SpacesDeviceRunWorkspaceProcessRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let processKey: String
    public let processTemplateID: String?

    public init(workspaceID: String, processKey: String, processTemplateID: String? = nil) {
        self.workspaceID = workspaceID
        self.processKey = processKey
        self.processTemplateID = processTemplateID
    }
}

public struct SpacesDeviceWorkspaceProcessMutationRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let processID: String?
    public let processKey: String?
    public let processTemplateID: String?

    public init(workspaceID: String, processID: String? = nil, processKey: String? = nil, processTemplateID: String? = nil) {
        self.workspaceID = workspaceID
        self.processID = processID
        self.processKey = processKey
        self.processTemplateID = processTemplateID
    }
}

public struct SpacesDeviceCodingAgentMutationRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let agentID: String?

    public init(workspaceID: String, agentID: String? = nil) {
        self.workspaceID = workspaceID
        self.agentID = agentID
    }
}

/// Renames a coding-agent row, addressed by the agent session id its overview row carries.
public struct SpacesDeviceAgentSessionRenameRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let agentID: String
    /// The row's new name. An empty (or whitespace-only) title clears the rename rather than setting
    /// one, restoring the name the agent reports for itself — the only way back from a rename, and the
    /// reason this command never rejects an empty title.
    public let title: String

    public init(workspaceID: String, agentID: String, title: String) {
        self.workspaceID = workspaceID
        self.agentID = agentID
        self.title = title
    }
}

/// A one-shot read of a terminal session's state.
public struct SpacesDeviceTerminalSessionRequest: Codable, Sendable, Equatable {
    public let sessionID: String
    /// Whether the reader wants the session's screen on the response. A reader that already has a frame
    /// coming from somewhere else asks for false and is answered with the session's metadata alone, so the
    /// daemon spends no full-grid capture or encode and nothing decodes a frame that would be dropped. The
    /// connect bootstrap read is that reader: the subscription it is issued alongside delivers its own
    /// initial frame.
    public let includesRenderUpdate: Bool

    public init(sessionID: String, includesRenderUpdate: Bool) {
        self.sessionID = sessionID
        self.includesRenderUpdate = includesRenderUpdate
    }
}

/// One-shot agent input for a terminal session (`spaces terminal send text/bytes --device`). Unlike
/// `terminalControl`, this is not attachment- or owner-epoch-gated: orchestrator agents write into
/// sessions they never render, so the bearer token is the whole authorization.
public struct SpacesDeviceTerminalInputRequest: Codable, Sendable, Equatable {
    public let sessionID: String
    public let text: String?
    public let bytes: Data?
    public let appendNewline: Bool

    public init(sessionID: String, text: String? = nil, bytes: Data? = nil, appendNewline: Bool = false) {
        self.sessionID = sessionID
        self.text = text
        self.bytes = bytes
        self.appendNewline = appendNewline
    }
}

/// Rendered plain-text tail of a terminal session's output (`spaces terminal tail --device`).
public struct SpacesDeviceTerminalTailRequest: Codable, Sendable, Equatable {
    public let sessionID: String
    public let lines: Int?

    public init(sessionID: String, lines: Int? = nil) {
        self.sessionID = sessionID
        self.lines = lines
    }
}

public struct SpacesDeviceTerminalOutputResult: Codable, Sendable, Equatable {
    public let text: String

    public init(text: String) { self.text = text }
}

/// A range of a terminal session's persisted output transcript, for client-local scrollback replay (an
/// ended session's final transcript, and a live session's fetched history). Read-only and not
/// interactivity-gated (it exposes the same append-only `output.log` bytes `tailTerminalOutput` already
/// renders), and works uniformly for local and remote devices.
///
/// Two reads, one command. Without `fromByteOffset` the daemon returns a suffix bounded by `maxBytes`,
/// cut at a parser-safe boundary and prefixed with a state preamble so the replay starts from the
/// terminal state the dropped head established. With `fromByteOffset` it returns exactly the bytes from
/// that offset to the end, with no cut and no preamble: those bytes continue a replay the client already
/// holds, so anything inserted or skipped would corrupt it, and an offset at the end simply reports the
/// current total with no data.
///
/// A continuation carries `fileIdentity`, the identity of the transcript file the client's bytes were
/// read from (`SpacesDeviceTerminalTranscriptResult.fileIdentity`). `output.log` is append-only only
/// until the daemon head-trims it, and a trim rewrites the file and renames a fresh one into its place,
/// so an offset alone cannot say whether it still names the content the client continues from. The
/// daemon serves the range only while the file it reads is the one that identity names, and otherwise
/// answers with a fresh suffix flagged `isSuffixRebuild` instead of bytes that do not follow the
/// client's own. A continuation that carries no identity is answered the same way. `maxBytes` bounds a
/// continuation exactly as it bounds a suffix read: a gap wider than the page the client asked for is
/// answered as that same flagged suffix rather than as an unbounded range.
public struct SpacesDeviceTerminalTranscriptRequest: Codable, Sendable, Equatable {
    public let sessionID: String
    public let maxBytes: Int
    public let fromByteOffset: Int?
    public let fileIdentity: UInt64?

    public init(sessionID: String, maxBytes: Int, fromByteOffset: Int? = nil, fileIdentity: UInt64? = nil) {
        self.sessionID = sessionID
        self.maxBytes = maxBytes
        self.fromByteOffset = fromByteOffset
        self.fileIdentity = fileIdentity
    }
}

/// Result of `terminalTranscript`.
///
/// The transcript travels as a raw DEFLATE stream in `compressedData`, the same primitive the render
/// update codec uses (`GhosttyRenderUpdateBodyCompression`), because terminal output is highly redundant
/// text and a megabyte page of it crosses a phone's link several times faster compressed. `byteCount` is
/// the length it inflates to, which is what the inflater is told; both are zero-length and zero when the
/// read returned no bytes (an empty transcript, or a continuation already at the end).
///
/// `startByteOffset` and `totalBytes` bracket the served bytes in `output.log`: the replay holds the
/// transcript from `startByteOffset` (zero means the whole file, so no deeper read exists) through
/// `totalBytes`, which is also where the client's next continuation read starts. A suffix read's payload
/// is longer than that range, because the state preamble in front of it exists nowhere in the file.
///
/// `runIdentity` is the run the transcript was read from. A client validates it against the run its
/// replay was armed against, so a fetch that straddles a relaunch (which truncates `output.log`) is
/// rejected rather than replayed under the earlier run's rows. It is nil when no runtime state exists for
/// the session.
///
/// `fileIdentity` names the transcript file these bytes were read from, taken from the same open handle
/// that produced them. A head-trim rewrites `output.log` and renames a fresh file into its place, which
/// leaves every offset in the file naming different content; the identity changes with it, while an
/// ordinary append leaves it alone. A client sends it back with its next continuation, and that is what
/// tells an appended file from a rewritten one.
///
/// `isSuffixRebuild` answers a continuation request the daemon could not serve as a continuation: the
/// bytes at `fromByteOffset` belong to a different file than the one the client read (a head-trim
/// replaced it), the request carried no `fileIdentity`, or the gap from that offset to the end is wider
/// than `maxBytes`. The payload is then the same preambled suffix a request without `fromByteOffset`
/// returns, and the client rebuilds its replay from it rather than appending it. It is false for every
/// other answer, including a request that carried no `fromByteOffset` at all.
public struct SpacesDeviceTerminalTranscriptResult: Codable, Sendable, Equatable {
    public let compressedData: Data
    public let byteCount: Int
    public let startByteOffset: UInt64
    public let totalBytes: UInt64
    public let fileIdentity: UInt64
    public let runIdentity: String?
    public let isSuffixRebuild: Bool

    public init(
        compressedData: Data, byteCount: Int, startByteOffset: UInt64, totalBytes: UInt64, fileIdentity: UInt64, runIdentity: String? = nil,
        isSuffixRebuild: Bool = false
    ) {
        self.compressedData = compressedData
        self.byteCount = byteCount
        self.startByteOffset = startByteOffset
        self.totalBytes = totalBytes
        self.fileIdentity = fileIdentity
        self.runIdentity = runIdentity
        self.isSuffixRebuild = isSuffixRebuild
    }
}

public enum SpacesDeviceTerminalControlAction: String, Codable, Sendable, Equatable {
    case attach
    case detach
    case heartbeat
    case takeover
    case send
    case key
    case clearScreen
    case resize
    case scroll
    case scrollToBottom
    case mouseButton
    case mouseMotion
    case setAppearance
}

public struct SpacesDeviceTerminalControlRequest: Codable, Sendable, Equatable {
    public let action: SpacesDeviceTerminalControlAction
    public let sessionID: String
    public let clientID: String?
    public let client: TerminalClient?
    public let attachmentMode: TerminalAttachmentMode?
    public let text: String?
    public let key: String?
    public let columns: Int?
    public let rows: Int?
    public let ownerEpoch: UInt64?
    public let resizeSerial: UInt64?
    public let scrollHorizontal: Double?
    public let scrollVertical: Double?
    public let scrollMods: Int32?
    public let scrollPointerX: Double?
    public let scrollPointerY: Double?
    public let scrollPointerMods: UInt32?
    public let mouseButton: UInt8?
    public let mousePressed: Bool?
    public let mousePointerX: Double?
    public let mousePointerY: Double?
    public let mousePointerMods: UInt32?
    public let appendNewline: Bool
    public let asPaste: Bool
    /// The attaching client's OS appearance (light/dark), carried on `attach` so a remote daemon can render
    /// its terminal with the client's theme variant. Mirrors `TerminalControlRequest.appearance`; without it
    /// the daemon keeps its default theme on the device-API attach path.
    public let appearance: ThemeAppearance?
    /// The render frame the requesting client currently displays, sent on `heartbeat`. A heartbeat
    /// answers with the session's state, and an identity that names the session's current frame lets that
    /// state omit the render update entirely (see `TerminalHeldFrameIdentity`).
    public let heldFrameIdentity: TerminalHeldFrameIdentity?
    /// Whether the requester wants the session's screen on the acknowledgment, for the controls whose
    /// answer carries session state at all (`TerminalControlCommand.includesSessionStateOnSuccess`, plus
    /// the Device API's heartbeat). The controls that echo no state ignore it. The requester decides
    /// rather than the daemon, because the two clients that take a session over need different answers:
    /// see `SpacesDeviceAPIServer.handleTerminalControlRequest`.
    public let includesRenderUpdate: Bool

    public init(
        action: SpacesDeviceTerminalControlAction, sessionID: String, clientID: String? = nil, client: TerminalClient? = nil,
        attachmentMode: TerminalAttachmentMode? = nil, text: String? = nil, key: String? = nil, columns: Int? = nil, rows: Int? = nil,
        ownerEpoch: UInt64? = nil, resizeSerial: UInt64? = nil, scrollHorizontal: Double? = nil, scrollVertical: Double? = nil,
        scrollMods: Int32? = nil, scrollPointerX: Double? = nil, scrollPointerY: Double? = nil, scrollPointerMods: UInt32? = nil,
        mouseButton: UInt8? = nil, mousePressed: Bool? = nil, mousePointerX: Double? = nil, mousePointerY: Double? = nil,
        mousePointerMods: UInt32? = nil, appendNewline: Bool = false, asPaste: Bool = false, appearance: ThemeAppearance? = nil,
        heldFrameIdentity: TerminalHeldFrameIdentity? = nil, includesRenderUpdate: Bool = true
    ) {
        self.action = action
        self.sessionID = sessionID
        self.clientID = clientID
        self.client = client
        self.attachmentMode = attachmentMode
        self.text = text
        self.key = key
        self.columns = columns
        self.rows = rows
        self.ownerEpoch = ownerEpoch
        self.resizeSerial = resizeSerial
        self.scrollHorizontal = scrollHorizontal
        self.scrollVertical = scrollVertical
        self.scrollMods = scrollMods
        self.scrollPointerX = scrollPointerX
        self.scrollPointerY = scrollPointerY
        self.scrollPointerMods = scrollPointerMods
        self.mouseButton = mouseButton
        self.mousePressed = mousePressed
        self.mousePointerX = mousePointerX
        self.mousePointerY = mousePointerY
        self.mousePointerMods = mousePointerMods
        self.appendNewline = appendNewline
        self.asPaste = asPaste
        self.appearance = appearance
        self.heldFrameIdentity = heldFrameIdentity
        self.includesRenderUpdate = includesRenderUpdate
    }
}

public struct SpacesDeviceTerminalPasteImageRequest: Codable, Sendable, Equatable {
    public let sessionID: String
    public let clientID: String
    /// The owner generation the client composed this paste against, or `nil` when the client holds no
    /// cached render owner epoch — the same contract every other terminal input path uses, where `nil`
    /// means "do not epoch-gate this input". A client's cache is legitimately empty in normal operation,
    /// so an absent epoch must not read as epoch 0.
    public let ownerEpoch: UInt64?
    public let fileExtension: String
    public let imageData: Data

    public init(sessionID: String, clientID: String, ownerEpoch: UInt64?, fileExtension: String, imageData: Data) {
        self.sessionID = sessionID
        self.clientID = clientID
        self.ownerEpoch = ownerEpoch
        self.fileExtension = fileExtension
        self.imageData = imageData
    }
}

public struct SpacesDeviceTerminalSubscriptionRequest: Codable, Sendable, Equatable {
    public let sessionID: String
    public let clientID: String?

    public init(sessionID: String, clientID: String?) {
        self.sessionID = sessionID
        self.clientID = clientID
    }
}

public struct SpacesDeviceTerminalLinkResolveRequest: Codable, Sendable, Equatable {
    public let sessionID: String
    public let terminalLink: String

    public init(sessionID: String, terminalLink: String) {
        self.sessionID = sessionID
        self.terminalLink = terminalLink
    }
}

public struct SpacesDeviceTerminalLinkChunkRequest: Codable, Sendable, Equatable {
    public let sessionID: String
    public let terminalLinkID: String
    public let offset: Int64?
    public let limit: Int?

    public init(sessionID: String, terminalLinkID: String, offset: Int64?, limit: Int?) {
        self.sessionID = sessionID
        self.terminalLinkID = terminalLinkID
        self.offset = offset
        self.limit = limit
    }
}

/// Request to open a raw byte tunnel to a running workspace service. The daemon replies with a single
/// `ok` response line as usual, then the connection stops speaking newline-delimited JSON and becomes a
/// transparent byte pipe to the service (relayed for as long as the underlying connection stays open).
/// The client must finish reading that one response line before writing or reading tunnel bytes; nothing
/// after the line's trailing newline belongs to the Device API framing.
public struct SpacesDeviceServiceTunnelRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let serviceName: String

    public init(workspaceID: String, serviceName: String) {
        self.workspaceID = workspaceID
        self.serviceName = serviceName
    }
}

/// Request to open a raw byte tunnel to any loopback port on the device, framed exactly like
/// `SpacesDeviceServiceTunnelRequest`. The daemon dials `127.0.0.1:port` (then `::1`); any listening
/// port is allowed because a paired client already has full terminal access on the device.
public struct SpacesDevicePortTunnelRequest: Codable, Sendable, Equatable {
    public let port: Int

    public init(port: Int) { self.port = port }
}

/// Starts an arbitrary command in a new background workspace terminal on a paired device. The command
/// runs through the workspace's interactive login shell, matching a command typed into a Spaces terminal.
/// It intentionally does not require a recognized coding-agent executable: foreground detection promotes
/// a supported agent after it actually starts, while other commands remain ordinary workspace terminals.
public struct SpacesDeviceStartWorkspaceCommandSessionRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let command: String

    public init(workspaceID: String, command: String) {
        self.workspaceID = workspaceID
        self.command = command
    }

    private enum CodingKeys: String, CodingKey {
        case workspaceID
        case command
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        command = try container.decode(String.self, forKey: .command)
    }
}

/// Pins a coding-agent row under `name`, addressed by the agent session id its overview row carries. The
/// daemon refuses a row `SpacesDeviceAgentPinUnavailableReason` rules out, an empty name, and a name the
/// workspace already uses.
public struct SpacesDevicePinAgentSessionRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let agentID: String
    public let name: String

    public init(workspaceID: String, agentID: String, name: String) {
        self.workspaceID = workspaceID
        self.agentID = agentID
        self.name = name
    }
}

/// Addresses one pinned thread: unpinning it, or resuming it as a new terminal.
public struct SpacesDevicePinnedThreadRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let pinID: String

    public init(workspaceID: String, pinID: String) {
        self.workspaceID = workspaceID
        self.pinID = pinID
    }
}

/// Renames a pinned thread. Unlike a coding-agent rename, an empty name is refused: a pin has no reported
/// name to fall back to.
public struct SpacesDeviceRenamePinnedThreadRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let pinID: String
    public let name: String

    public init(workspaceID: String, pinID: String, name: String) {
        self.workspaceID = workspaceID
        self.pinID = pinID
        self.name = name
    }
}

/// Spawns a coding-agent terminal session on a paired device (`spaces agent spawn --device`). Unlike
/// the local profile spawn, `workspaceID` is required: a remote client has no shared working directory
/// to infer the owning workspace from, so it must name the workspace explicitly. The daemon gates
/// `command` against the supported-agent hook set before spawning, identical to the local path.
public struct SpacesDeviceSpawnAgentSessionRequest: Codable, Sendable, Equatable {
    public let workspaceID: String
    public let command: String
    public let title: String?
    /// The automation execution this spawn belongs to, when initiated by the daemon's scheduler. Threaded
    /// through to the daemon so it can attribute the spawned session to its run; nil for ordinary spawns,
    /// which preserves existing behavior.
    public let automationRunID: String?

    public init(workspaceID: String, command: String, title: String? = nil, automationRunID: String? = nil) {
        self.workspaceID = workspaceID
        self.command = command
        self.title = title
        self.automationRunID = automationRunID
    }

    private enum CodingKeys: String, CodingKey {
        case workspaceID
        case command
        case title
        case automationRunID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try container.decode(String.self, forKey: .workspaceID)
        command = try container.decode(String.self, forKey: .command)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        automationRunID = try container.decodeIfPresent(String.self, forKey: .automationRunID)
    }
}

/// Lists coding-agent sessions on a paired device (`spaces agent list/status --device`), and drives
/// remote spawn-readiness polling. `workspaceID` narrows to one workspace; `sessionID` narrows to the
/// agent bound to that terminal tracking id. Both optional: omitting them lists every agent.
public struct SpacesDeviceListAgentSessionsRequest: Codable, Sendable, Equatable {
    public let workspaceID: String?
    public let sessionID: String?

    public init(workspaceID: String? = nil, sessionID: String? = nil) {
        self.workspaceID = workspaceID
        self.sessionID = sessionID
    }

    private enum CodingKeys: String, CodingKey {
        case workspaceID
        case sessionID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workspaceID = try container.decodeIfPresent(String.self, forKey: .workspaceID)
        sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
    }
}

/// Replaces a coding agent's brief on a paired device (`spaces agent brief write --device`). `sessionID` is
/// the agent's terminal tracking id; `markdown` is the whole new document, and markdown that sanitizes to
/// nothing clears the brief.
public struct SpacesDeviceWriteAgentBriefRequest: Codable, Sendable, Equatable {
    public let sessionID: String
    public let markdown: String

    public init(sessionID: String, markdown: String) {
        self.sessionID = sessionID
        self.markdown = markdown
    }
}

/// Names the coding agent a brief read or clear on a paired device addresses (`spaces agent brief
/// read --device`, `spaces agent brief clear --device`) by its terminal tracking id.
public struct SpacesDeviceAgentBriefRequest: Codable, Sendable, Equatable {
    public let sessionID: String

    public init(sessionID: String) { self.sessionID = sessionID }
}

/// Kills a coding-agent session on a paired device by its child terminal session id (`spaces agent kill
/// --device`). Routes through the daemon's `killAgentSession` flow, which mirrors the local `.agentKill`
/// path exactly: a hook-signaled child is told it exited (its subscribers notified) before the stop
/// deletes its row, and a not-yet-signaled `.agent`-kind session is terminated. Unlike
/// `stopWorkspaceTerminal`, no `workspaceID` is carried — the daemon resolves the owning workspace
/// itself, and a pre-signal session has no agent row to resolve it from anyway.
public struct SpacesDeviceKillAgentSessionRequest: Codable, Sendable, Equatable {
    public let sessionID: String

    public init(sessionID: String) { self.sessionID = sessionID }
}

/// One coding-agent session as reported to orchestration clients over the Device API
/// (`listAgentSessions`, `writeAgentBrief`, `clearAgentBrief`). Mirrors `TerminalServiceAgentSessionRow`:
/// the agent's live status, the headline of its brief, the full project/workspace context, and
/// `lastSignalAt`, the readiness marker, nil until the agent's hooks emit their first lifecycle signal.
public struct SpacesDeviceAgentSessionRow: Codable, Sendable, Equatable {
    public let id: String
    public let terminalSessionID: String?
    public let agent: String?
    public let label: String?
    public let status: String
    /// The brief's one-line headline (`AgentBriefSummary`), derived by the device's daemon; nil when the
    /// agent has no brief. The full document is read with `readAgentBrief`.
    public let briefSummary: String?
    /// When the brief was last written or cleared, nil when it never was.
    public let briefUpdatedAt: String?
    public let projectID: String
    public let projectName: String
    public let workspaceID: String
    public let workspaceName: String
    /// Absolute path to the workspace's directory (worktree), so an orchestrator can locate it on disk.
    public let workspaceDir: String
    public let branch: String?
    public let updatedAt: String
    public let lastSignalAt: String?

    public init(
        id: String, terminalSessionID: String?, agent: String?, label: String?, status: String, briefSummary: String?, briefUpdatedAt: String?,
        projectID: String, projectName: String, workspaceID: String, workspaceName: String, workspaceDir: String, branch: String?, updatedAt: String,
        lastSignalAt: String?
    ) {
        self.id = id
        self.terminalSessionID = terminalSessionID
        self.agent = agent
        self.label = label
        self.status = status
        self.briefSummary = briefSummary
        self.briefUpdatedAt = briefUpdatedAt
        self.projectID = projectID
        self.projectName = projectName
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.workspaceDir = workspaceDir
        self.branch = branch
        self.updatedAt = updatedAt
        self.lastSignalAt = lastSignalAt
    }
}

/// Wraps the agent-session rows returned by `listAgentSessions`, `writeAgentBrief`, and `clearAgentBrief`.
public struct SpacesDeviceAgentSessionsResult: Codable, Sendable, Equatable {
    public let rows: [SpacesDeviceAgentSessionRow]

    public init(rows: [SpacesDeviceAgentSessionRow]) { self.rows = rows }
}

/// A coding agent's full brief, answered by `readAgentBrief`. `brief` is nil when the agent has none;
/// `updatedAt` is when the brief was last written or cleared, nil when it never was.
public struct SpacesDeviceAgentBriefResult: Codable, Sendable, Equatable {
    /// The agent's terminal session id, the one the read addressed.
    public let sessionID: String
    public let brief: String?
    public let updatedAt: String?

    public init(sessionID: String, brief: String?, updatedAt: String?) {
        self.sessionID = sessionID
        self.brief = brief
        self.updatedAt = updatedAt
    }
}

/// Answers the restore offer a device is making, naming the record the client acted on. The generation
/// is the whole point of the payload: a client can be looking at an offer the daemon has already
/// replaced (a second unclean exit, say), and the daemon refuses a mismatch rather than restoring a set
/// the user never saw. Carried by both answers, because Skip discards a record and must discard the one
/// the user actually dismissed.
public struct SpacesDeviceRestorableSessionsRequest: Codable, Sendable, Equatable {
    public let generation: String

    public init(generation: String) { self.generation = generation }
}

/// A captured row a Restore could not bring back, so the client can say which agents are not coming and
/// why instead of letting them disappear behind an answer that reported success.
public struct SpacesDeviceRestoredSessionFailure: Codable, Sendable, Equatable {
    /// Which captured row failed. The client reports the failure under the label it showed that row
    /// under, which it finds by this id: two sessions of the same agent kind in one workspace are told
    /// apart by their titles, and only the client knows how the row was worded in the list.
    public let sessionID: String
    /// The captured session's title, for a client that cannot find the row (the record was answered from
    /// a surface built on an earlier capture).
    public let title: String
    /// Why the relaunch failed, in the daemon's own words (the workspace is gone, the command is
    /// invalid), which is the part a user can act on.
    public let message: String

    public init(sessionID: String, title: String, message: String) {
        self.sessionID = sessionID
        self.title = title
        self.message = message
    }
}

/// What `restoreSessions` brought back: each captured session id mapped to the id of the session now
/// running in its place, plus the rows that could not be relaunched at all.
///
/// The record is cleared either way, so the failures are reported here or nowhere: a row whose workspace
/// is gone fails the same way on every attempt, and keeping it in the record would offer it forever.
public struct SpacesDeviceRestoredSessionsResult: Codable, Sendable, Equatable {
    public let newSessionIDsByCapturedSessionID: [String: String]
    public let failures: [SpacesDeviceRestoredSessionFailure]

    public init(newSessionIDsByCapturedSessionID: [String: String], failures: [SpacesDeviceRestoredSessionFailure] = []) {
        self.newSessionIDsByCapturedSessionID = newSessionIDsByCapturedSessionID
        self.failures = failures
    }
}

/// Names an automation by id for the delete/trigger Device API commands. A one-field struct (rather than a
/// bare string) keeps the command payloads uniform with the rest of the Device API contract.
public struct SpacesDeviceAutomationReference: Codable, Sendable, Equatable {
    public let id: String

    public init(id: String) { self.id = id }
}

/// Names an automation run by id for the run-cancel Device API command.
public struct SpacesDeviceAutomationRunReference: Codable, Sendable, Equatable {
    public let runID: String

    public init(runID: String) { self.runID = runID }
}

/// Automations returned by the create/update/list Device API commands (create/update return the affected
/// automation as a one-element list, matching how `writeAgentBrief` returns its single row).
public struct SpacesDeviceAutomationsResult: Codable, Sendable, Equatable {
    public let rows: [TerminalServiceAutomationSummary]

    public init(rows: [TerminalServiceAutomationSummary]) { self.rows = rows }
}

/// Automation runs returned by the runs-list/trigger/run-cancel Device API commands.
public struct SpacesDeviceAutomationRunsResult: Codable, Sendable, Equatable {
    public let rows: [TerminalServiceAutomationRunSummary]

    public init(rows: [TerminalServiceAutomationRunSummary]) { self.rows = rows }
}

public enum SpacesDeviceAPICommand: Sendable, Equatable {
    case pair(SpacesDevicePairRequest)
    case ping
    /// Frozen-core command: read the daemon's wire protocol + restart-impact status.
    /// Its request/result shape is contractually stable so an incompatible client can
    /// still negotiate versions and read the restart-impact report.
    case daemonStatus
    /// Frozen-core command: ask the daemon to restart itself (graceful shutdown; the OS service
    /// manager respawns it from the updated binary). Used by iOS and remote clients that cannot
    /// restart the daemon out of band. Contractually stable for the same reason as `daemonStatus`.
    case requestDaemonRestart
    /// Frozen-core command: ask a daemon that can update itself to download and install the newest
    /// release on its channel. Never renamed, removed, or payload-changed, so a newer client can update
    /// an older-wire daemon that has the feature. The daemon replies `capabilityMissing` when it cannot
    /// update itself.
    case startDaemonSelfUpdate
    /// Choose which release channel a self-updating daemon follows. Persisted on the daemon, which
    /// re-checks its feed right away.
    case setDaemonUpdateChannel(SpacesDeviceDaemonUpdateChannelRequest)
    case overview
    case createProject(SpacesDeviceProjectCreateRequest)
    case previewGitProject(SpacesDeviceGitProjectPreviewRequest)
    case deleteProject(SpacesDeviceProjectReference)
    case importProject(SpacesDeviceProjectImportRequest)
    case exportProject(SpacesDeviceProjectReference)
    case previewProject(SpacesDeviceProjectPreviewRequest)
    case listDirectories(SpacesDeviceDirectoryListRequest)
    case workspaceCreateOptions(SpacesDeviceWorkspaceCreateOptionsRequest)
    case createWorkspace(SpacesDeviceWorkspaceCreateRequest)
    case launchWorkspace(SpacesDeviceWorkspaceLifecycleRequest)
    case stopWorkspace(SpacesDeviceWorkspaceLifecycleRequest)
    case restartWorkspace(SpacesDeviceWorkspaceLifecycleRequest)
    case archiveWorkspace(SpacesDeviceWorkspaceArchiveRequest)
    case runWorkspaceSetup(SpacesDeviceWorkspaceReference)
    case updateProjectConfig(SpacesDeviceProjectConfigUpdateRequest)
    case updateProjectMetadata(SpacesDeviceProjectMetadataUpdateRequest)
    case updateWorkspaceConfig(SpacesDeviceWorkspaceConfigUpdateRequest)
    case updateWorkspaceMetadata(SpacesDeviceWorkspaceMetadataUpdateRequest)
    case openWorkspaceTerminal(SpacesDeviceWorkspaceReference)
    /// Starts an arbitrary command in a background workspace terminal. Agent classification is deferred
    /// to the regular foreground detector so the command is never constrained to configured presets.
    case startWorkspaceCommandSession(SpacesDeviceStartWorkspaceCommandSessionRequest)
    /// Replaces a shell lost without an exit with a fresh one; see `SpacesDeviceResumeLostShellRequest`.
    case resumeLostShell(SpacesDeviceResumeLostShellRequest)
    case stopWorkspaceTerminal(SpacesDeviceWorkspaceTerminalRequest)
    /// Stops a workspace terminal only when the daemon finds it idle at a bare shell prompt: the
    /// close of the pane that owned an ad hoc terminal. A terminal with a real foreground process, a
    /// surviving owner attachment, or a configured owner is kept and stays recoverable.
    case stopWorkspaceTerminalIfBareShell(SpacesDeviceWorkspaceTerminalRequest)
    case renameTerminalSession(SpacesDeviceTerminalSessionRenameRequest)
    case runWorkspaceProcess(SpacesDeviceRunWorkspaceProcessRequest)
    case stopWorkspaceProcess(SpacesDeviceWorkspaceProcessMutationRequest)
    case restartWorkspaceProcess(SpacesDeviceWorkspaceProcessMutationRequest)
    case stopCodingAgent(SpacesDeviceCodingAgentMutationRequest)
    /// Renames a coding-agent row whose name lives on its session rather than in the workspace config.
    case renameAgentSession(SpacesDeviceAgentSessionRenameRequest)
    /// Pins a coding-agent row as a named, resumable thread; see `SpacesDevicePinAgentSessionRequest`.
    case pinAgentSession(SpacesDevicePinAgentSessionRequest)
    /// Removes a pin. A running pin's row stays, keeping the pin's name; a not-running pin disappears.
    case unpinThread(SpacesDevicePinnedThreadRequest)
    case renamePinnedThread(SpacesDeviceRenamePinnedThreadRequest)
    /// Resumes a not-running pin as a new terminal in its workspace, returning the launched session.
    case resumePinnedThread(SpacesDevicePinnedThreadRequest)
    /// Dismisses alerts on the device so the dismissal reaches every client; see `SpacesDeviceDismissAlertsRequest`.
    case dismissAlerts(SpacesDeviceDismissAlertsRequest)
    /// Stores the calling phone's push registration on its pairing record; see `SpacesDeviceRegisterPushNotificationsRequest`.
    case registerPushNotifications(SpacesDeviceRegisterPushNotificationsRequest)
    /// Clears the calling phone's push registration and drops this device's counts from its badge.
    case unregisterPushNotifications(SpacesDeviceUnregisterPushNotificationsRequest)
    /// Reports that the user stayed on a terminal; see `SpacesDeviceVisitTerminalSessionRequest`.
    case visitTerminalSession(SpacesDeviceVisitTerminalSessionRequest)
    case setComeBackLater(SpacesDeviceSetComeBackLaterRequest)
    case state(SpacesDeviceTerminalSessionRequest)
    case terminalControl(SpacesDeviceTerminalControlRequest)
    case terminalPasteImage(SpacesDeviceTerminalPasteImageRequest)
    case sendTerminalInput(SpacesDeviceTerminalInputRequest)
    case tailTerminalOutput(SpacesDeviceTerminalTailRequest)
    /// Reads a range of a terminal session's persisted output transcript for client-local scrollback
    /// replay, for a live pane as well as an ended one: a bounded suffix that builds a replay, a
    /// continuation from a byte offset that extends one the client already holds, and the rebuild that
    /// answers a continuation the daemon cannot serve. Read-only.
    case terminalTranscript(SpacesDeviceTerminalTranscriptRequest)
    case subscribe(SpacesDeviceTerminalSubscriptionRequest)
    case resolveTerminalLink(SpacesDeviceTerminalLinkResolveRequest)
    case readTerminalLinkChunk(SpacesDeviceTerminalLinkChunkRequest)
    /// Long-lived subscription that streams the device overview whenever the
    /// remote daemon's database changes, so paired clients stay live without
    /// polling. No payload: one overview stream per connection.
    case subscribeDeviceOverview
    /// Long-lived subscription that streams `SpacesDeviceResourcesFrame`s measuring the daemon's own
    /// machine. The daemon samples only while a client holds this subscription. No payload: one
    /// device-wide stream.
    case subscribeDeviceResources
    /// Reports availability + Spaces hook-install status for supported coding agents on the daemon host.
    case agentHooksStatus
    /// Reads the weekly subscription limit each supported coding agent reports on the daemon host. No payload.
    case readAgentUsage
    /// Idempotently installs Spaces lifecycle hooks for the requested coding agents on the daemon host.
    case installAgentHooks(SpacesDeviceInstallAgentHooksRequest)
    /// Records the agent's own trust in the Spaces hooks installed on the daemon host, through the agent
    /// itself, and answers with fresh status like `installAgentHooks`.
    case trustAgentHooks(SpacesDeviceTrustAgentHooksRequest)
    /// Stops Codex's shared background server on the daemon host, which ends the Codex sessions running on
    /// it, and answers with fresh status like `installAgentHooks`. Not safe to replay: a replay after a
    /// lost reply would end sessions the user started in between.
    case stopCodexSharedServer
    /// Spawns a coding-agent terminal session on the daemon host after the same hook gate as the local
    /// spawn, then returns the created session so the client can poll readiness. Remote ad-hoc-command
    /// session creation, the Device API's missing spawn primitive.
    case spawnAgentSession(SpacesDeviceSpawnAgentSessionRequest)
    /// Lists coding-agent sessions on the daemon host (orchestration list/status + remote readiness).
    case listAgentSessions(SpacesDeviceListAgentSessionsRequest)
    /// Replaces a coding agent's brief on the daemon host, returning its updated row.
    case writeAgentBrief(SpacesDeviceWriteAgentBriefRequest)
    /// Reads a coding agent's full brief on the daemon host.
    case readAgentBrief(SpacesDeviceAgentBriefRequest)
    /// Clears a coding agent's brief on the daemon host, returning its updated row.
    case clearAgentBrief(SpacesDeviceAgentBriefRequest)
    /// Kills a coding-agent session on the daemon host by its child terminal session id, the remote
    /// counterpart of the local `.agentKill` command. Routes through the daemon's `killAgentSession`
    /// flow so a hook-signaled child's subscribers are told it exited before its row is deleted.
    case killAgentSession(SpacesDeviceKillAgentSessionRequest)
    /// Hijacks the connection into a raw byte tunnel to a workspace service after one `ok` response line.
    case openServiceTunnel(SpacesDeviceServiceTunnelRequest)
    /// Hijacks the connection into a raw byte tunnel to a loopback port on the daemon host after one `ok` response line.
    case openPortTunnel(SpacesDevicePortTunnelRequest)
    /// Automation authoring + control on the daemon host, the remote counterparts of the profile-socket
    /// automation commands. Each routes through the daemon's one live automation scheduler, so a local and
    /// a remote caller drive the same scheduler state.
    case createAutomation(TerminalServiceAutomationFields)
    case updateAutomation(TerminalServiceAutomationUpdatePayload)
    /// Overrides only the automation's next occurrence; the cron schedule resumes after it fires.
    case setAutomationNextRun(TerminalServiceAutomationNextRunPayload)
    case deleteAutomation(SpacesDeviceAutomationReference)
    case listAutomations
    case listAutomationRuns(TerminalServiceAutomationRunsListPayload)
    case triggerAutomation(SpacesDeviceAutomationReference)
    case cancelAutomationRun(SpacesDeviceAutomationRunReference)
    /// Ends the still-live coding-agent sessions attributed to a terminal automation run. The remote
    /// counterpart of the profile-socket `automationEndAgents` command; leaves the run status untouched.
    case endAutomationAgents(SpacesDeviceAutomationRunReference)
    /// Relaunches every coding-agent session in the device's outstanding restorable record, resuming each
    /// agent's own conversation where it reported one, and clears the record.
    case restoreSessions(SpacesDeviceRestorableSessionsRequest)
    /// Discards the outstanding restorable record without relaunching anything.
    case discardRestorableSessions(SpacesDeviceRestorableSessionsRequest)
    /// Reads one file inside a workspace's checkout, capped at 10 MiB. Read-only.
    case workspaceFileRead(SpacesDeviceWorkspaceFileReadRequest)
    /// Reads one file from an explicit immutable Git revision inside a workspace repository, capped at 10 MiB. Read-only.
    case workspaceRevisionFileRead(SpacesDeviceWorkspaceRevisionFileReadRequest)
    /// Compare-and-swap write to one file inside a workspace's checkout; see
    /// `SpacesDeviceWorkspaceFileWriteRequest`.
    case workspaceFileWrite(SpacesDeviceWorkspaceFileWriteRequest)
    /// Creates an empty directory inside a workspace's checkout; see
    /// `SpacesDeviceWorkspaceFileCreateDirectoryRequest`.
    case workspaceFileCreateDirectory(SpacesDeviceWorkspaceFileCreateDirectoryRequest)
    /// Renames or moves one file or directory inside a workspace's checkout; see
    /// `SpacesDeviceWorkspaceFileRenameRequest`.
    case workspaceFileRename(SpacesDeviceWorkspaceFileRenameRequest)
    /// Deletes one file or directory inside a workspace's checkout; see `SpacesDeviceWorkspaceFileDeleteRequest`.
    case workspaceFileDelete(SpacesDeviceWorkspaceFileDeleteRequest)
    /// Lists every path inside a workspace's checkout the user would consider part of the workspace; see
    /// `SpacesDeviceWorkspaceFileListRequest`. Read-only.
    case workspaceFileList(SpacesDeviceWorkspaceFileListRequest)
    case workspaceRefList(SpacesDeviceWorkspaceRefListRequest)
    /// Reads one bounded metadata chunk before the client starts fetching bounded patch ranges.
    case workspaceDiffManifestChunk(SpacesDeviceWorkspaceDiffManifestChunkRequest)
    /// Releases a daemon-held diff manifest and any unfinished child patch transfers.
    case workspaceDiffManifestRelease(SpacesDeviceWorkspaceDiffManifestReleaseRequest)
    case workspaceDiffFileChunk(SpacesDeviceWorkspaceDiffFileChunkRequest)
    /// Long-lived subscription that streams a workspace/ref scope's `scopeSignature` whenever it changes
    /// (notify-then-pull; see `SpacesDeviceWorkspaceDiffSignatureFrame`). The client re-issues
    /// `workspaceDiffManifestChunk` when it sees a new signature. Shares its payload shape with that manifest
    /// (`refName == nil` scopes to uncommitted changes; a non-nil `refName` scopes to that ref's
    /// merge-base) since the two commands are subscribing to and fetching the same scope's diff.
    case subscribeWorkspaceDiffSignature(SpacesDeviceWorkspaceDiffRequest)
    /// Long-lived subscription that streams a single workspace-relative file's content hash whenever it
    /// changes (notify-then-pull; see `SpacesDeviceWorkspaceFileSignatureFrame`). Mirrors
    /// `subscribeWorkspaceDiffSignature`'s architecture but scopes to one file's `sha256`/`missing` state
    /// rather than a diff scope's `scopeSignature`; the Swift host (not the web app) decides when to
    /// (re)point this subscription, driven by `workspaceFileRead` completions.
    case subscribeWorkspaceFileSignature(SpacesDeviceWorkspaceFileSignatureRequest)
    /// Long-lived subscription that streams one workspace's full `workspaceFileList` signature whenever
    /// membership changes (notify-then-pull; see `SpacesDeviceWorkspaceFileListSignatureFrame`).
    case subscribeWorkspaceFileListSignature(SpacesDeviceWorkspaceFileListSignatureRequest)
    /// Draft review comments for the code pane's diff view (see `SpacesDeviceReviewComment`). Comments
    /// are DB-backed per the locked v1 architecture decision (survive-restart and iOS/remote-Linux
    /// parity fall out of daemon-side storage), not held client-side.
    case workspaceReviewCommentList(SpacesDeviceWorkspaceReviewCommentListRequest)
    case workspaceReviewCommentUpsert(SpacesDeviceWorkspaceReviewCommentUpsertRequest)
    case workspaceReviewCommentDelete(SpacesDeviceWorkspaceReviewCommentDeleteRequest)
    case workspaceReviewCommentsSend(SpacesDeviceWorkspaceReviewCommentsSendRequest)
    /// Reads the device's saved prompt library. Read-only.
    case listSavedPrompts
    case createSavedPrompt(SpacesDeviceSavedPromptFields)
    case updateSavedPrompt(SpacesDeviceSavedPromptUpdateRequest)
    case deleteSavedPrompt(SpacesDeviceSavedPromptReference)
    /// Records that a prompt was copied, which moves it to the top of the library.
    case recordSavedPromptUse(SpacesDeviceSavedPromptReference)
    /// Searches the coding-agent conversations in the agents' own stores on the device. Read-only.
    case searchAgentSessions(SpacesDeviceAgentSessionSearchRequest)
    /// Focuses the terminal already running a conversation found by `searchAgentSessions`, else resumes it
    /// in a new terminal in the workspace the hit named, returning the session like `resumePinnedThread`.
    case resumeAgentSession(SpacesDeviceResumeAgentSessionRequest)
    /// Lists the TCP ports on the device that a process listens on through its loopback (a pure read).
    case listListeningPorts

    public var name: String {
        switch self {
        case .pair: "pair"
        case .ping: "ping"
        case .daemonStatus: "daemonStatus"
        case .requestDaemonRestart: "requestDaemonRestart"
        case .startDaemonSelfUpdate: "startDaemonSelfUpdate"
        case .setDaemonUpdateChannel: "setDaemonUpdateChannel"
        case .overview: "overview"
        case .createProject: "createProject"
        case .previewGitProject: "previewGitProject"
        case .deleteProject: "deleteProject"
        case .importProject: "importProject"
        case .exportProject: "exportProject"
        case .previewProject: "previewProject"
        case .listDirectories: "listDirectories"
        case .workspaceCreateOptions: "workspaceCreateOptions"
        case .createWorkspace: "createWorkspace"
        case .launchWorkspace: "launchWorkspace"
        case .stopWorkspace: "stopWorkspace"
        case .restartWorkspace: "restartWorkspace"
        case .archiveWorkspace: "archiveWorkspace"
        case .runWorkspaceSetup: "runWorkspaceSetup"
        case .updateProjectConfig: "updateProjectConfig"
        case .updateProjectMetadata: "updateProjectMetadata"
        case .updateWorkspaceConfig: "updateWorkspaceConfig"
        case .updateWorkspaceMetadata: "updateWorkspaceMetadata"
        case .openWorkspaceTerminal: "openWorkspaceTerminal"
        case .startWorkspaceCommandSession: "startWorkspaceCommandSession"
        case .resumeLostShell: "resumeLostShell"
        case .stopWorkspaceTerminal: "stopWorkspaceTerminal"
        case .stopWorkspaceTerminalIfBareShell: "stopWorkspaceTerminalIfBareShell"
        case .renameTerminalSession: "renameTerminalSession"
        case .runWorkspaceProcess: "runWorkspaceProcess"
        case .stopWorkspaceProcess: "stopWorkspaceProcess"
        case .restartWorkspaceProcess: "restartWorkspaceProcess"
        case .stopCodingAgent: "stopCodingAgent"
        case .renameAgentSession: "renameAgentSession"
        case .pinAgentSession: "pinAgentSession"
        case .unpinThread: "unpinThread"
        case .renamePinnedThread: "renamePinnedThread"
        case .resumePinnedThread: "resumePinnedThread"
        case .dismissAlerts: "dismissAlerts"
        case .registerPushNotifications: "registerPushNotifications"
        case .unregisterPushNotifications: "unregisterPushNotifications"
        case .visitTerminalSession: "visitTerminalSession"
        case .setComeBackLater: "setComeBackLater"
        case .state: "state"
        case .terminalControl(let payload): payload.action.rawValue
        case .terminalPasteImage: "terminalPasteImage"
        case .sendTerminalInput: "sendTerminalInput"
        case .tailTerminalOutput: "tailTerminalOutput"
        case .terminalTranscript: "terminalTranscript"
        case .subscribe: "subscribe"
        case .resolveTerminalLink: "resolveTerminalLink"
        case .readTerminalLinkChunk: "readTerminalLinkChunk"
        case .subscribeDeviceOverview: "subscribeDeviceOverview"
        case .subscribeDeviceResources: "subscribeDeviceResources"
        case .agentHooksStatus: "agentHooksStatus"
        case .readAgentUsage: "readAgentUsage"
        case .installAgentHooks: "installAgentHooks"
        case .trustAgentHooks: "trustAgentHooks"
        case .stopCodexSharedServer: "stopCodexSharedServer"
        case .spawnAgentSession: "spawnAgentSession"
        case .listAgentSessions: "listAgentSessions"
        case .writeAgentBrief: "writeAgentBrief"
        case .readAgentBrief: "readAgentBrief"
        case .clearAgentBrief: "clearAgentBrief"
        case .killAgentSession: "killAgentSession"
        case .openServiceTunnel: "openServiceTunnel"
        case .openPortTunnel: "openPortTunnel"
        case .createAutomation: "createAutomation"
        case .updateAutomation: "updateAutomation"
        case .setAutomationNextRun: "setAutomationNextRun"
        case .deleteAutomation: "deleteAutomation"
        case .listAutomations: "listAutomations"
        case .listAutomationRuns: "listAutomationRuns"
        case .triggerAutomation: "triggerAutomation"
        case .cancelAutomationRun: "cancelAutomationRun"
        case .endAutomationAgents: "endAutomationAgents"
        case .workspaceFileRead: "workspaceFileRead"
        case .workspaceRevisionFileRead: "workspaceRevisionFileRead"
        case .workspaceFileWrite: "workspaceFileWrite"
        case .workspaceFileCreateDirectory: "workspaceFileCreateDirectory"
        case .workspaceFileRename: "workspaceFileRename"
        case .workspaceFileDelete: "workspaceFileDelete"
        case .workspaceFileList: "workspaceFileList"
        case .workspaceRefList: "workspaceRefList"
        case .workspaceDiffManifestChunk: "workspaceDiffManifestChunk"
        case .workspaceDiffManifestRelease: "workspaceDiffManifestRelease"
        case .workspaceDiffFileChunk: "workspaceDiffFileChunk"
        case .subscribeWorkspaceDiffSignature: "subscribeWorkspaceDiffSignature"
        case .subscribeWorkspaceFileSignature: "subscribeWorkspaceFileSignature"
        case .subscribeWorkspaceFileListSignature: "subscribeWorkspaceFileListSignature"
        case .workspaceReviewCommentList: "workspaceReviewCommentList"
        case .workspaceReviewCommentUpsert: "workspaceReviewCommentUpsert"
        case .workspaceReviewCommentDelete: "workspaceReviewCommentDelete"
        case .workspaceReviewCommentsSend: "workspaceReviewCommentsSend"
        case .listSavedPrompts: "listSavedPrompts"
        case .createSavedPrompt: "createSavedPrompt"
        case .updateSavedPrompt: "updateSavedPrompt"
        case .deleteSavedPrompt: "deleteSavedPrompt"
        case .recordSavedPromptUse: "recordSavedPromptUse"
        case .searchAgentSessions: "searchAgentSessions"
        case .resumeAgentSession: "resumeAgentSession"
        case .listListeningPorts: "listListeningPorts"
        case .restoreSessions: "restoreSessions"
        case .discardRestorableSessions: "discardRestorableSessions"
        }
    }

    public var terminalSessionID: String? {
        switch self {
        case .stopWorkspaceTerminal(let payload): payload.sessionID
        case .stopWorkspaceTerminalIfBareShell(let payload): payload.sessionID
        case .renameTerminalSession(let payload): payload.sessionID
        case .state(let payload): payload.sessionID
        case .terminalControl(let payload): payload.sessionID
        case .terminalPasteImage(let payload): payload.sessionID
        case .sendTerminalInput(let payload): payload.sessionID
        case .workspaceReviewCommentsSend(let payload): payload.sessionID
        case .tailTerminalOutput(let payload): payload.sessionID
        case .terminalTranscript(let payload): payload.sessionID
        case .subscribe(let payload): payload.sessionID
        case .resolveTerminalLink(let payload): payload.sessionID
        case .readTerminalLinkChunk(let payload): payload.sessionID
        default: nil
        }
    }

    public var terminalClientID: String? {
        switch self {
        case .terminalControl(let payload): payload.clientID
        case .terminalPasteImage(let payload): payload.clientID
        case .subscribe(let payload): payload.clientID
        default: nil
        }
    }

    public var isPairingCommand: Bool {
        if case .pair = self { return true }
        return false
    }

    public var isSubscriptionCommand: Bool {
        switch self {
        case .subscribe, .subscribeDeviceOverview, .subscribeDeviceResources, .subscribeWorkspaceDiffSignature, .subscribeWorkspaceFileSignature,
            .subscribeWorkspaceFileListSignature:
            true
        default: false
        }
    }

    /// True for the device-resources subscription, which streams machine measurements rather than
    /// terminal state and is not tied to a terminal session.
    public var isDeviceResourcesSubscription: Bool {
        if case .subscribeDeviceResources = self { return true }
        return false
    }

    /// True for the device-overview subscription, which streams overview payloads
    /// rather than terminal state and is not tied to a terminal session.
    public var isDeviceOverviewSubscription: Bool {
        if case .subscribeDeviceOverview = self { return true }
        return false
    }

    /// True for the per-workspace diff-signature subscription (notify-then-pull; see
    /// `SpacesDeviceWorkspaceDiffSignatureFrame`), which streams a small change-detection token rather than
    /// terminal state and is not tied to a terminal session.
    public var isWorkspaceDiffSignatureSubscription: Bool {
        if case .subscribeWorkspaceDiffSignature = self { return true }
        return false
    }

    /// The (workspace, ref, lastCommit) scope a `subscribeWorkspaceDiffSignature` subscription is for, so
    /// the transport layer can key its per-scope producer socket without re-decoding the command payload.
    /// `refName == nil, lastCommit == false` is the uncommitted-changes scope, matching the manifest's
    /// convention.
    public var workspaceDiffSignatureScope: (workspaceID: String, refName: String?, lastCommit: Bool)? {
        if case .subscribeWorkspaceDiffSignature(let payload) = self { return (payload.workspaceID, payload.refName, payload.lastCommit) }
        return nil
    }

    /// True for the per-file signature subscription, which streams a single file's content-hash state
    /// rather than terminal state and is not tied to a terminal session.
    public var isWorkspaceFileSignatureSubscription: Bool {
        if case .subscribeWorkspaceFileSignature = self { return true }
        return false
    }

    /// The (workspace, path) scope a `subscribeWorkspaceFileSignature` subscription is for, so the
    /// transport layer can key its per-scope producer socket without re-decoding the command payload.
    /// Unlike `workspaceDiffSignatureScope`'s `refName`, `path` is not optional — a file-signature
    /// subscription always names exactly one path.
    public var workspaceFileSignatureScope: (workspaceID: String, path: String)? {
        if case .subscribeWorkspaceFileSignature(let payload) = self { return (payload.workspaceID, payload.path) }
        return nil
    }

    public var workspaceFileListSignatureWorkspaceID: String? {
        if case .subscribeWorkspaceFileListSignature(let payload) = self { return payload.workspaceID }
        return nil
    }

    /// True for commands that hand the connection over to a raw byte tunnel after one `ok` response line.
    public var isTunnelCommand: Bool {
        switch self {
        case .openServiceTunnel, .openPortTunnel: return true
        default: return false
        }
    }

    /// True for any command that stops speaking newline-delimited JSON after its response — either a
    /// long-lived subscription stream or a one-shot pipe handover — so the connection handler must not
    /// treat the connection as request/response after issuing the response.
    public var hijacksConnection: Bool { isSubscriptionCommand || isTunnelCommand }

    // Every case below is a pure read of product state, except the diff stream's daemon-private lifecycle.
    // Its manifest release and patch cancellation are idempotent cleanup; chunk retries reuse the
    // manifest-bound patch file (including the retained final range) rather than duplicating a visible
    // effect. Commands that mutate durable user state stay excluded even if they are read-heavy (e.g.
    // review-comment upsert/delete/send).
    var isSafeToReplayAfterConnectionFailure: Bool {
        switch self {
        case .ping, .daemonStatus, .overview, .previewProject, .previewGitProject, .listDirectories, .workspaceCreateOptions, .state,
            .resolveTerminalLink, .readTerminalLinkChunk, .tailTerminalOutput, .terminalTranscript, .agentHooksStatus, .readAgentUsage,
            .listAgentSessions, .readAgentBrief, .listAutomations, .listAutomationRuns, .workspaceFileRead, .workspaceRevisionFileRead,
            .workspaceFileList, .workspaceRefList, .workspaceDiffManifestChunk, .workspaceDiffManifestRelease, .workspaceDiffFileChunk,
            .workspaceReviewCommentList, .listSavedPrompts, .searchAgentSessions, .listListeningPorts:
            true
        default: false
        }
    }
}

extension SpacesDeviceAPICommand: Codable {
    private enum CodingKeys: String, CodingKey {
        case pair
        case ping
        case daemonStatus
        case requestDaemonRestart
        case startDaemonSelfUpdate
        case setDaemonUpdateChannel
        case overview
        case createProject
        case previewGitProject
        case deleteProject
        case importProject
        case exportProject
        case previewProject
        case listDirectories
        case workspaceCreateOptions
        case createWorkspace
        case launchWorkspace
        case stopWorkspace
        case restartWorkspace
        case archiveWorkspace
        case runWorkspaceSetup
        case updateProjectConfig
        case updateProjectMetadata
        case updateWorkspaceConfig
        case updateWorkspaceMetadata
        case openWorkspaceTerminal
        case startWorkspaceCommandSession
        case resumeLostShell
        case stopWorkspaceTerminal
        case stopWorkspaceTerminalIfBareShell
        case renameTerminalSession
        case runWorkspaceProcess
        case stopWorkspaceProcess
        case restartWorkspaceProcess
        case stopCodingAgent
        case renameAgentSession
        case pinAgentSession
        case unpinThread
        case renamePinnedThread
        case resumePinnedThread
        case dismissAlerts
        case registerPushNotifications
        case unregisterPushNotifications
        case visitTerminalSession
        case setComeBackLater
        case state
        case terminalControl
        case terminalPasteImage
        case sendTerminalInput
        case tailTerminalOutput
        case terminalTranscript
        case subscribe
        case resolveTerminalLink
        case readTerminalLinkChunk
        case subscribeDeviceOverview
        case subscribeDeviceResources
        case agentHooksStatus
        case readAgentUsage
        case installAgentHooks
        case trustAgentHooks
        case stopCodexSharedServer
        case spawnAgentSession
        case listAgentSessions
        case writeAgentBrief
        case readAgentBrief
        case clearAgentBrief
        case killAgentSession
        case openServiceTunnel
        case openPortTunnel
        case createAutomation
        case updateAutomation
        case setAutomationNextRun
        case deleteAutomation
        case listAutomations
        case listAutomationRuns
        case triggerAutomation
        case cancelAutomationRun
        case endAutomationAgents
        case restoreSessions
        case discardRestorableSessions
        case workspaceFileRead
        case workspaceRevisionFileRead
        case workspaceFileWrite
        case workspaceFileCreateDirectory
        case workspaceFileRename
        case workspaceFileDelete
        case workspaceFileList
        case workspaceRefList
        case workspaceDiffManifestChunk
        case workspaceDiffManifestRelease
        case workspaceDiffFileChunk
        case subscribeWorkspaceDiffSignature
        case subscribeWorkspaceFileSignature
        case subscribeWorkspaceFileListSignature
        case workspaceReviewCommentList
        case workspaceReviewCommentUpsert
        case workspaceReviewCommentDelete
        case workspaceReviewCommentsSend
        case listSavedPrompts
        case createSavedPrompt
        case updateSavedPrompt
        case deleteSavedPrompt
        case recordSavedPromptUse
        case searchAgentSessions
        case resumeAgentSession
        case listListeningPorts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Device API command must contain exactly one payload."))
        }
        switch key {
        case .pair: self = .pair(try container.decode(SpacesDevicePairRequest.self, forKey: key))
        case .ping:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .ping
        case .daemonStatus:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .daemonStatus
        case .requestDaemonRestart:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .requestDaemonRestart
        case .startDaemonSelfUpdate:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .startDaemonSelfUpdate
        case .setDaemonUpdateChannel: self = .setDaemonUpdateChannel(try container.decode(SpacesDeviceDaemonUpdateChannelRequest.self, forKey: key))
        case .overview:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .overview
        case .createProject: self = .createProject(try container.decode(SpacesDeviceProjectCreateRequest.self, forKey: key))
        case .previewGitProject: self = .previewGitProject(try container.decode(SpacesDeviceGitProjectPreviewRequest.self, forKey: key))
        case .deleteProject: self = .deleteProject(try container.decode(SpacesDeviceProjectReference.self, forKey: key))
        case .importProject: self = .importProject(try container.decode(SpacesDeviceProjectImportRequest.self, forKey: key))
        case .exportProject: self = .exportProject(try container.decode(SpacesDeviceProjectReference.self, forKey: key))
        case .previewProject: self = .previewProject(try container.decode(SpacesDeviceProjectPreviewRequest.self, forKey: key))
        case .listDirectories: self = .listDirectories(try container.decode(SpacesDeviceDirectoryListRequest.self, forKey: key))
        case .workspaceCreateOptions:
            self = .workspaceCreateOptions(try container.decode(SpacesDeviceWorkspaceCreateOptionsRequest.self, forKey: key))
        case .createWorkspace: self = .createWorkspace(try container.decode(SpacesDeviceWorkspaceCreateRequest.self, forKey: key))
        case .launchWorkspace: self = .launchWorkspace(try container.decode(SpacesDeviceWorkspaceLifecycleRequest.self, forKey: key))
        case .stopWorkspace: self = .stopWorkspace(try container.decode(SpacesDeviceWorkspaceLifecycleRequest.self, forKey: key))
        case .restartWorkspace: self = .restartWorkspace(try container.decode(SpacesDeviceWorkspaceLifecycleRequest.self, forKey: key))
        case .archiveWorkspace: self = .archiveWorkspace(try container.decode(SpacesDeviceWorkspaceArchiveRequest.self, forKey: key))
        case .runWorkspaceSetup: self = .runWorkspaceSetup(try container.decode(SpacesDeviceWorkspaceReference.self, forKey: key))
        case .updateProjectConfig: self = .updateProjectConfig(try container.decode(SpacesDeviceProjectConfigUpdateRequest.self, forKey: key))
        case .updateProjectMetadata: self = .updateProjectMetadata(try container.decode(SpacesDeviceProjectMetadataUpdateRequest.self, forKey: key))
        case .updateWorkspaceConfig: self = .updateWorkspaceConfig(try container.decode(SpacesDeviceWorkspaceConfigUpdateRequest.self, forKey: key))
        case .updateWorkspaceMetadata:
            self = .updateWorkspaceMetadata(try container.decode(SpacesDeviceWorkspaceMetadataUpdateRequest.self, forKey: key))
        case .openWorkspaceTerminal: self = .openWorkspaceTerminal(try container.decode(SpacesDeviceWorkspaceReference.self, forKey: key))
        case .startWorkspaceCommandSession:
            self = .startWorkspaceCommandSession(try container.decode(SpacesDeviceStartWorkspaceCommandSessionRequest.self, forKey: key))
        case .resumeLostShell: self = .resumeLostShell(try container.decode(SpacesDeviceResumeLostShellRequest.self, forKey: key))
        case .stopWorkspaceTerminal: self = .stopWorkspaceTerminal(try container.decode(SpacesDeviceWorkspaceTerminalRequest.self, forKey: key))
        case .stopWorkspaceTerminalIfBareShell:
            self = .stopWorkspaceTerminalIfBareShell(try container.decode(SpacesDeviceWorkspaceTerminalRequest.self, forKey: key))
        case .renameTerminalSession: self = .renameTerminalSession(try container.decode(SpacesDeviceTerminalSessionRenameRequest.self, forKey: key))
        case .runWorkspaceProcess: self = .runWorkspaceProcess(try container.decode(SpacesDeviceRunWorkspaceProcessRequest.self, forKey: key))
        case .stopWorkspaceProcess: self = .stopWorkspaceProcess(try container.decode(SpacesDeviceWorkspaceProcessMutationRequest.self, forKey: key))
        case .restartWorkspaceProcess:
            self = .restartWorkspaceProcess(try container.decode(SpacesDeviceWorkspaceProcessMutationRequest.self, forKey: key))
        case .stopCodingAgent: self = .stopCodingAgent(try container.decode(SpacesDeviceCodingAgentMutationRequest.self, forKey: key))
        case .renameAgentSession: self = .renameAgentSession(try container.decode(SpacesDeviceAgentSessionRenameRequest.self, forKey: key))
        case .pinAgentSession: self = .pinAgentSession(try container.decode(SpacesDevicePinAgentSessionRequest.self, forKey: key))
        case .unpinThread: self = .unpinThread(try container.decode(SpacesDevicePinnedThreadRequest.self, forKey: key))
        case .renamePinnedThread: self = .renamePinnedThread(try container.decode(SpacesDeviceRenamePinnedThreadRequest.self, forKey: key))
        case .resumePinnedThread: self = .resumePinnedThread(try container.decode(SpacesDevicePinnedThreadRequest.self, forKey: key))
        case .dismissAlerts: self = .dismissAlerts(try container.decode(SpacesDeviceDismissAlertsRequest.self, forKey: key))
        case .registerPushNotifications:
            self = .registerPushNotifications(try container.decode(SpacesDeviceRegisterPushNotificationsRequest.self, forKey: key))
        case .unregisterPushNotifications:
            self = .unregisterPushNotifications(try container.decode(SpacesDeviceUnregisterPushNotificationsRequest.self, forKey: key))
        case .visitTerminalSession: self = .visitTerminalSession(try container.decode(SpacesDeviceVisitTerminalSessionRequest.self, forKey: key))
        case .setComeBackLater: self = .setComeBackLater(try container.decode(SpacesDeviceSetComeBackLaterRequest.self, forKey: key))
        case .state: self = .state(try container.decode(SpacesDeviceTerminalSessionRequest.self, forKey: key))
        case .terminalControl: self = .terminalControl(try container.decode(SpacesDeviceTerminalControlRequest.self, forKey: key))
        case .terminalPasteImage: self = .terminalPasteImage(try container.decode(SpacesDeviceTerminalPasteImageRequest.self, forKey: key))
        case .sendTerminalInput: self = .sendTerminalInput(try container.decode(SpacesDeviceTerminalInputRequest.self, forKey: key))
        case .tailTerminalOutput: self = .tailTerminalOutput(try container.decode(SpacesDeviceTerminalTailRequest.self, forKey: key))
        case .terminalTranscript: self = .terminalTranscript(try container.decode(SpacesDeviceTerminalTranscriptRequest.self, forKey: key))
        case .subscribe: self = .subscribe(try container.decode(SpacesDeviceTerminalSubscriptionRequest.self, forKey: key))
        case .resolveTerminalLink: self = .resolveTerminalLink(try container.decode(SpacesDeviceTerminalLinkResolveRequest.self, forKey: key))
        case .readTerminalLinkChunk: self = .readTerminalLinkChunk(try container.decode(SpacesDeviceTerminalLinkChunkRequest.self, forKey: key))
        case .subscribeDeviceOverview:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .subscribeDeviceOverview
        case .subscribeDeviceResources:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .subscribeDeviceResources
        case .agentHooksStatus:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .agentHooksStatus
        case .readAgentUsage:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .readAgentUsage
        case .installAgentHooks: self = .installAgentHooks(try container.decode(SpacesDeviceInstallAgentHooksRequest.self, forKey: key))
        case .trustAgentHooks: self = .trustAgentHooks(try container.decode(SpacesDeviceTrustAgentHooksRequest.self, forKey: key))
        case .stopCodexSharedServer:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .stopCodexSharedServer
        case .spawnAgentSession: self = .spawnAgentSession(try container.decode(SpacesDeviceSpawnAgentSessionRequest.self, forKey: key))
        case .listAgentSessions: self = .listAgentSessions(try container.decode(SpacesDeviceListAgentSessionsRequest.self, forKey: key))
        case .writeAgentBrief: self = .writeAgentBrief(try container.decode(SpacesDeviceWriteAgentBriefRequest.self, forKey: key))
        case .readAgentBrief: self = .readAgentBrief(try container.decode(SpacesDeviceAgentBriefRequest.self, forKey: key))
        case .clearAgentBrief: self = .clearAgentBrief(try container.decode(SpacesDeviceAgentBriefRequest.self, forKey: key))
        case .killAgentSession: self = .killAgentSession(try container.decode(SpacesDeviceKillAgentSessionRequest.self, forKey: key))
        case .openServiceTunnel: self = .openServiceTunnel(try container.decode(SpacesDeviceServiceTunnelRequest.self, forKey: key))
        case .openPortTunnel: self = .openPortTunnel(try container.decode(SpacesDevicePortTunnelRequest.self, forKey: key))
        case .createAutomation: self = .createAutomation(try container.decode(TerminalServiceAutomationFields.self, forKey: key))
        case .updateAutomation: self = .updateAutomation(try container.decode(TerminalServiceAutomationUpdatePayload.self, forKey: key))
        case .setAutomationNextRun: self = .setAutomationNextRun(try container.decode(TerminalServiceAutomationNextRunPayload.self, forKey: key))
        case .deleteAutomation: self = .deleteAutomation(try container.decode(SpacesDeviceAutomationReference.self, forKey: key))
        case .listAutomations:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .listAutomations
        case .listAutomationRuns: self = .listAutomationRuns(try container.decode(TerminalServiceAutomationRunsListPayload.self, forKey: key))
        case .triggerAutomation: self = .triggerAutomation(try container.decode(SpacesDeviceAutomationReference.self, forKey: key))
        case .cancelAutomationRun: self = .cancelAutomationRun(try container.decode(SpacesDeviceAutomationRunReference.self, forKey: key))
        case .endAutomationAgents: self = .endAutomationAgents(try container.decode(SpacesDeviceAutomationRunReference.self, forKey: key))
        case .restoreSessions: self = .restoreSessions(try container.decode(SpacesDeviceRestorableSessionsRequest.self, forKey: key))
        case .discardRestorableSessions:
            self = .discardRestorableSessions(try container.decode(SpacesDeviceRestorableSessionsRequest.self, forKey: key))
        case .workspaceFileRead: self = .workspaceFileRead(try container.decode(SpacesDeviceWorkspaceFileReadRequest.self, forKey: key))
        case .workspaceRevisionFileRead:
            self = .workspaceRevisionFileRead(try container.decode(SpacesDeviceWorkspaceRevisionFileReadRequest.self, forKey: key))
        case .workspaceFileWrite: self = .workspaceFileWrite(try container.decode(SpacesDeviceWorkspaceFileWriteRequest.self, forKey: key))
        case .workspaceFileCreateDirectory:
            self = .workspaceFileCreateDirectory(try container.decode(SpacesDeviceWorkspaceFileCreateDirectoryRequest.self, forKey: key))
        case .workspaceFileRename: self = .workspaceFileRename(try container.decode(SpacesDeviceWorkspaceFileRenameRequest.self, forKey: key))
        case .workspaceFileDelete: self = .workspaceFileDelete(try container.decode(SpacesDeviceWorkspaceFileDeleteRequest.self, forKey: key))
        case .workspaceFileList: self = .workspaceFileList(try container.decode(SpacesDeviceWorkspaceFileListRequest.self, forKey: key))
        case .workspaceRefList: self = .workspaceRefList(try container.decode(SpacesDeviceWorkspaceRefListRequest.self, forKey: key))
        case .workspaceDiffManifestChunk:
            self = .workspaceDiffManifestChunk(try container.decode(SpacesDeviceWorkspaceDiffManifestChunkRequest.self, forKey: key))
        case .workspaceDiffManifestRelease:
            self = .workspaceDiffManifestRelease(try container.decode(SpacesDeviceWorkspaceDiffManifestReleaseRequest.self, forKey: key))
        case .workspaceDiffFileChunk:
            self = .workspaceDiffFileChunk(try container.decode(SpacesDeviceWorkspaceDiffFileChunkRequest.self, forKey: key))
        case .subscribeWorkspaceDiffSignature:
            self = .subscribeWorkspaceDiffSignature(try container.decode(SpacesDeviceWorkspaceDiffRequest.self, forKey: key))
        case .subscribeWorkspaceFileSignature:
            self = .subscribeWorkspaceFileSignature(try container.decode(SpacesDeviceWorkspaceFileSignatureRequest.self, forKey: key))
        case .subscribeWorkspaceFileListSignature:
            self = .subscribeWorkspaceFileListSignature(try container.decode(SpacesDeviceWorkspaceFileListSignatureRequest.self, forKey: key))
        case .workspaceReviewCommentList:
            self = .workspaceReviewCommentList(try container.decode(SpacesDeviceWorkspaceReviewCommentListRequest.self, forKey: key))
        case .workspaceReviewCommentUpsert:
            self = .workspaceReviewCommentUpsert(try container.decode(SpacesDeviceWorkspaceReviewCommentUpsertRequest.self, forKey: key))
        case .workspaceReviewCommentDelete:
            self = .workspaceReviewCommentDelete(try container.decode(SpacesDeviceWorkspaceReviewCommentDeleteRequest.self, forKey: key))
        case .workspaceReviewCommentsSend:
            self = .workspaceReviewCommentsSend(try container.decode(SpacesDeviceWorkspaceReviewCommentsSendRequest.self, forKey: key))
        case .listSavedPrompts: self = .listSavedPrompts
        case .createSavedPrompt: self = .createSavedPrompt(try container.decode(SpacesDeviceSavedPromptFields.self, forKey: key))
        case .updateSavedPrompt: self = .updateSavedPrompt(try container.decode(SpacesDeviceSavedPromptUpdateRequest.self, forKey: key))
        case .deleteSavedPrompt: self = .deleteSavedPrompt(try container.decode(SpacesDeviceSavedPromptReference.self, forKey: key))
        case .recordSavedPromptUse: self = .recordSavedPromptUse(try container.decode(SpacesDeviceSavedPromptReference.self, forKey: key))
        case .searchAgentSessions: self = .searchAgentSessions(try container.decode(SpacesDeviceAgentSessionSearchRequest.self, forKey: key))
        case .resumeAgentSession: self = .resumeAgentSession(try container.decode(SpacesDeviceResumeAgentSessionRequest.self, forKey: key))
        case .listListeningPorts:
            _ = try container.decode(SpacesDeviceAPIEmptyPayload.self, forKey: key)
            self = .listListeningPorts
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pair(let payload): try container.encode(payload, forKey: .pair)
        case .ping: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .ping)
        case .daemonStatus: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .daemonStatus)
        case .requestDaemonRestart: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .requestDaemonRestart)
        case .startDaemonSelfUpdate: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .startDaemonSelfUpdate)
        case .setDaemonUpdateChannel(let payload): try container.encode(payload, forKey: .setDaemonUpdateChannel)
        case .overview: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .overview)
        case .createProject(let payload): try container.encode(payload, forKey: .createProject)
        case .previewGitProject(let payload): try container.encode(payload, forKey: .previewGitProject)
        case .deleteProject(let payload): try container.encode(payload, forKey: .deleteProject)
        case .importProject(let payload): try container.encode(payload, forKey: .importProject)
        case .exportProject(let payload): try container.encode(payload, forKey: .exportProject)
        case .previewProject(let payload): try container.encode(payload, forKey: .previewProject)
        case .listDirectories(let payload): try container.encode(payload, forKey: .listDirectories)
        case .workspaceCreateOptions(let payload): try container.encode(payload, forKey: .workspaceCreateOptions)
        case .createWorkspace(let payload): try container.encode(payload, forKey: .createWorkspace)
        case .launchWorkspace(let payload): try container.encode(payload, forKey: .launchWorkspace)
        case .stopWorkspace(let payload): try container.encode(payload, forKey: .stopWorkspace)
        case .restartWorkspace(let payload): try container.encode(payload, forKey: .restartWorkspace)
        case .archiveWorkspace(let payload): try container.encode(payload, forKey: .archiveWorkspace)
        case .runWorkspaceSetup(let payload): try container.encode(payload, forKey: .runWorkspaceSetup)
        case .updateProjectConfig(let payload): try container.encode(payload, forKey: .updateProjectConfig)
        case .updateProjectMetadata(let payload): try container.encode(payload, forKey: .updateProjectMetadata)
        case .updateWorkspaceConfig(let payload): try container.encode(payload, forKey: .updateWorkspaceConfig)
        case .updateWorkspaceMetadata(let payload): try container.encode(payload, forKey: .updateWorkspaceMetadata)
        case .openWorkspaceTerminal(let payload): try container.encode(payload, forKey: .openWorkspaceTerminal)
        case .startWorkspaceCommandSession(let payload): try container.encode(payload, forKey: .startWorkspaceCommandSession)
        case .resumeLostShell(let payload): try container.encode(payload, forKey: .resumeLostShell)
        case .stopWorkspaceTerminal(let payload): try container.encode(payload, forKey: .stopWorkspaceTerminal)
        case .stopWorkspaceTerminalIfBareShell(let payload): try container.encode(payload, forKey: .stopWorkspaceTerminalIfBareShell)
        case .renameTerminalSession(let payload): try container.encode(payload, forKey: .renameTerminalSession)
        case .runWorkspaceProcess(let payload): try container.encode(payload, forKey: .runWorkspaceProcess)
        case .stopWorkspaceProcess(let payload): try container.encode(payload, forKey: .stopWorkspaceProcess)
        case .restartWorkspaceProcess(let payload): try container.encode(payload, forKey: .restartWorkspaceProcess)
        case .stopCodingAgent(let payload): try container.encode(payload, forKey: .stopCodingAgent)
        case .renameAgentSession(let payload): try container.encode(payload, forKey: .renameAgentSession)
        case .pinAgentSession(let payload): try container.encode(payload, forKey: .pinAgentSession)
        case .unpinThread(let payload): try container.encode(payload, forKey: .unpinThread)
        case .renamePinnedThread(let payload): try container.encode(payload, forKey: .renamePinnedThread)
        case .resumePinnedThread(let payload): try container.encode(payload, forKey: .resumePinnedThread)
        case .dismissAlerts(let payload): try container.encode(payload, forKey: .dismissAlerts)
        case .registerPushNotifications(let payload): try container.encode(payload, forKey: .registerPushNotifications)
        case .unregisterPushNotifications(let payload): try container.encode(payload, forKey: .unregisterPushNotifications)
        case .visitTerminalSession(let payload): try container.encode(payload, forKey: .visitTerminalSession)
        case .setComeBackLater(let payload): try container.encode(payload, forKey: .setComeBackLater)
        case .state(let payload): try container.encode(payload, forKey: .state)
        case .terminalControl(let payload): try container.encode(payload, forKey: .terminalControl)
        case .terminalPasteImage(let payload): try container.encode(payload, forKey: .terminalPasteImage)
        case .sendTerminalInput(let payload): try container.encode(payload, forKey: .sendTerminalInput)
        case .tailTerminalOutput(let payload): try container.encode(payload, forKey: .tailTerminalOutput)
        case .terminalTranscript(let payload): try container.encode(payload, forKey: .terminalTranscript)
        case .subscribe(let payload): try container.encode(payload, forKey: .subscribe)
        case .resolveTerminalLink(let payload): try container.encode(payload, forKey: .resolveTerminalLink)
        case .readTerminalLinkChunk(let payload): try container.encode(payload, forKey: .readTerminalLinkChunk)
        case .subscribeDeviceOverview: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .subscribeDeviceOverview)
        case .subscribeDeviceResources: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .subscribeDeviceResources)
        case .agentHooksStatus: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .agentHooksStatus)
        case .readAgentUsage: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .readAgentUsage)
        case .installAgentHooks(let payload): try container.encode(payload, forKey: .installAgentHooks)
        case .trustAgentHooks(let payload): try container.encode(payload, forKey: .trustAgentHooks)
        case .stopCodexSharedServer: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .stopCodexSharedServer)
        case .spawnAgentSession(let payload): try container.encode(payload, forKey: .spawnAgentSession)
        case .listAgentSessions(let payload): try container.encode(payload, forKey: .listAgentSessions)
        case .writeAgentBrief(let payload): try container.encode(payload, forKey: .writeAgentBrief)
        case .readAgentBrief(let payload): try container.encode(payload, forKey: .readAgentBrief)
        case .clearAgentBrief(let payload): try container.encode(payload, forKey: .clearAgentBrief)
        case .killAgentSession(let payload): try container.encode(payload, forKey: .killAgentSession)
        case .openServiceTunnel(let payload): try container.encode(payload, forKey: .openServiceTunnel)
        case .openPortTunnel(let payload): try container.encode(payload, forKey: .openPortTunnel)
        case .createAutomation(let payload): try container.encode(payload, forKey: .createAutomation)
        case .updateAutomation(let payload): try container.encode(payload, forKey: .updateAutomation)
        case .setAutomationNextRun(let payload): try container.encode(payload, forKey: .setAutomationNextRun)
        case .deleteAutomation(let payload): try container.encode(payload, forKey: .deleteAutomation)
        case .listAutomations: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .listAutomations)
        case .listAutomationRuns(let payload): try container.encode(payload, forKey: .listAutomationRuns)
        case .triggerAutomation(let payload): try container.encode(payload, forKey: .triggerAutomation)
        case .cancelAutomationRun(let payload): try container.encode(payload, forKey: .cancelAutomationRun)
        case .endAutomationAgents(let payload): try container.encode(payload, forKey: .endAutomationAgents)
        case .restoreSessions(let payload): try container.encode(payload, forKey: .restoreSessions)
        case .discardRestorableSessions(let payload): try container.encode(payload, forKey: .discardRestorableSessions)
        case .workspaceFileRead(let payload): try container.encode(payload, forKey: .workspaceFileRead)
        case .workspaceRevisionFileRead(let payload): try container.encode(payload, forKey: .workspaceRevisionFileRead)
        case .workspaceFileWrite(let payload): try container.encode(payload, forKey: .workspaceFileWrite)
        case .workspaceFileCreateDirectory(let payload): try container.encode(payload, forKey: .workspaceFileCreateDirectory)
        case .workspaceFileRename(let payload): try container.encode(payload, forKey: .workspaceFileRename)
        case .workspaceFileDelete(let payload): try container.encode(payload, forKey: .workspaceFileDelete)
        case .workspaceFileList(let payload): try container.encode(payload, forKey: .workspaceFileList)
        case .workspaceRefList(let payload): try container.encode(payload, forKey: .workspaceRefList)
        case .workspaceDiffManifestChunk(let payload): try container.encode(payload, forKey: .workspaceDiffManifestChunk)
        case .workspaceDiffManifestRelease(let payload): try container.encode(payload, forKey: .workspaceDiffManifestRelease)
        case .workspaceDiffFileChunk(let payload): try container.encode(payload, forKey: .workspaceDiffFileChunk)
        case .subscribeWorkspaceDiffSignature(let payload): try container.encode(payload, forKey: .subscribeWorkspaceDiffSignature)
        case .subscribeWorkspaceFileSignature(let payload): try container.encode(payload, forKey: .subscribeWorkspaceFileSignature)
        case .subscribeWorkspaceFileListSignature(let payload): try container.encode(payload, forKey: .subscribeWorkspaceFileListSignature)
        case .workspaceReviewCommentList(let payload): try container.encode(payload, forKey: .workspaceReviewCommentList)
        case .workspaceReviewCommentUpsert(let payload): try container.encode(payload, forKey: .workspaceReviewCommentUpsert)
        case .workspaceReviewCommentDelete(let payload): try container.encode(payload, forKey: .workspaceReviewCommentDelete)
        case .workspaceReviewCommentsSend(let payload): try container.encode(payload, forKey: .workspaceReviewCommentsSend)
        case .listSavedPrompts: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .listSavedPrompts)
        case .createSavedPrompt(let payload): try container.encode(payload, forKey: .createSavedPrompt)
        case .updateSavedPrompt(let payload): try container.encode(payload, forKey: .updateSavedPrompt)
        case .deleteSavedPrompt(let payload): try container.encode(payload, forKey: .deleteSavedPrompt)
        case .recordSavedPromptUse(let payload): try container.encode(payload, forKey: .recordSavedPromptUse)
        case .searchAgentSessions(let payload): try container.encode(payload, forKey: .searchAgentSessions)
        case .resumeAgentSession(let payload): try container.encode(payload, forKey: .resumeAgentSession)
        case .listListeningPorts: try container.encode(SpacesDeviceAPIEmptyPayload(), forKey: .listListeningPorts)
        }
    }
}

public struct SpacesDeviceAPIRequest: Codable, Sendable, Equatable {
    public let authToken: String?
    public let clientApp: SpacesDeviceClientApp?
    public let command: SpacesDeviceAPICommand

    public init(command: SpacesDeviceAPICommand, authToken: String? = nil, clientApp: SpacesDeviceClientApp? = nil) {
        self.authToken = authToken
        self.clientApp = clientApp
        self.command = command
    }

    public var commandName: String { command.name }
    public var sessionID: String? { command.terminalSessionID }
    public var clientID: String? { command.terminalClientID }
    var isSafeToReplayAfterConnectionFailure: Bool { command.isSafeToReplayAfterConnectionFailure }
}

public struct SpacesDeviceIssuedAuthTokenResult: Codable, Sendable, Equatable {
    public let authToken: String

    public init(authToken: String) { self.authToken = authToken }
}

public struct SpacesDeviceMutationResult: Codable, Sendable, Equatable {
    public let overview: SpacesDeviceOverviewPayload?
    public let projectID: String?
    public let workspaceID: String?
    public let sessionID: String?
    /// The exact terminal session a mutation launched, carried directly so a client can still open it
    /// even if the refreshed overview no longer lists it by the time the response is built.
    public let launchedTerminalSession: SpacesDeviceTerminalSessionSummary?
    /// A failure-only report on something the user asked for beyond the mutation itself: deleting a
    /// workspace's branches reports a branch skipped as protected, no branch name recorded, or a git error
    /// deleting the branch. `nil` when there is nothing to report, including when the requested branches
    /// were deleted cleanly or were already gone, which is what lets a client show it only when something
    /// went wrong.
    public let notice: String?
    /// The outcome of a mutation that decides for itself whether to act: `stopWorkspaceTerminalIfBareShell`
    /// reports `true` when it terminated the session and `false` when it kept it (a real foreground
    /// process, a surviving owner attachment, or a configured owner). `nil` for every other mutation,
    /// which has no such choice to report.
    public let terminatedTerminalSession: Bool?
    /// `createProject` reports whether the new project's configuration was imported from the repository's
    /// `spaces.yaml`; a create carrying a reviewed configuration reports `false`. `nil` for every other
    /// mutation.
    public let spacesYAMLImported: Bool?
    /// `resumeLostShell` reports the lost session its `sessionID` replaced, so a client can retarget the
    /// pane showing it. `nil` for every other mutation.
    public let replacedSessionID: String?

    public init(
        overview: SpacesDeviceOverviewPayload? = nil, projectID: String? = nil, workspaceID: String? = nil, sessionID: String? = nil,
        launchedTerminalSession: SpacesDeviceTerminalSessionSummary? = nil, notice: String? = nil, terminatedTerminalSession: Bool? = nil,
        spacesYAMLImported: Bool? = nil, replacedSessionID: String? = nil
    ) {
        self.replacedSessionID = replacedSessionID
        self.overview = overview
        self.projectID = projectID
        self.workspaceID = workspaceID
        self.sessionID = sessionID
        self.launchedTerminalSession = launchedTerminalSession
        self.notice = notice
        self.terminatedTerminalSession = terminatedTerminalSession
        self.spacesYAMLImported = spacesYAMLImported
    }
}

public enum SpacesDeviceAPIResult: Sendable, Equatable {
    case issuedAuthToken(SpacesDeviceIssuedAuthTokenResult)
    case daemonStatus(TerminalServiceDaemonStatus)
    case overview(SpacesDeviceOverviewPayload)
    case terminalState(GhosttyRemoteSessionStatePayload)
    case workspaceCreateOptions(SpacesDeviceWorkspaceCreateOptions)
    case projectPreview(SpacesDeviceProjectPreview)
    case gitProjectPreview(SpacesDeviceGitProjectPreview)
    case directorySuggestions(SpacesDeviceDirectorySuggestions)
    case mutation(SpacesDeviceMutationResult)
    case terminalLinkMetadata(SpacesDeviceTerminalLinkMetadata)
    case terminalLinkChunk(SpacesDeviceTerminalLinkChunk)
    case terminalOutput(SpacesDeviceTerminalOutputResult)
    case terminalTranscript(SpacesDeviceTerminalTranscriptResult)
    case agentHooksStatus(SpacesAgentHooksStatusPayload)
    case agentHooksInstall(AgentHookInstallOutcome)
    case agentUsage(SpacesDeviceAgentUsageResult)
    case agentSessions(SpacesDeviceAgentSessionsResult)
    case agentBrief(SpacesDeviceAgentBriefResult)
    case automations(SpacesDeviceAutomationsResult)
    case automationRuns(SpacesDeviceAutomationRunsResult)
    case workspaceFileRead(SpacesDeviceWorkspaceFileReadResult)
    case workspaceRevisionFileRead(SpacesDeviceWorkspaceRevisionFileReadResult)
    case workspaceFileWrite(SpacesDeviceWorkspaceFileWriteResult)
    case workspaceFileList(SpacesDeviceWorkspaceFileListResult)
    case workspaceRefList(SpacesDeviceWorkspaceRefListResult)
    case workspaceDiffManifestChunk(SpacesDeviceWorkspaceDiffManifestChunkResult)
    case workspaceDiffFileChunk(SpacesDeviceWorkspaceDiffFileChunkResult)
    case workspaceReviewCommentList(SpacesDeviceWorkspaceReviewCommentListResult)
    case workspaceReviewCommentUpsert(SpacesDeviceWorkspaceReviewCommentUpsertResult)
    case restoredSessions(SpacesDeviceRestoredSessionsResult)
    case savedPrompts(SpacesDeviceSavedPromptsResult)
    case agentSessionSearch(SpacesDeviceAgentSessionSearchResult)
    case listeningPorts(SpacesDeviceListeningPortsResult)
}

extension SpacesDeviceAPIResult: Codable {
    private enum CodingKeys: String, CodingKey {
        case issuedAuthToken
        case daemonStatus
        case overview
        case terminalState
        case workspaceCreateOptions
        case projectPreview
        case gitProjectPreview
        case directorySuggestions
        case mutation
        case terminalLinkMetadata
        case terminalLinkChunk
        case terminalOutput
        case terminalTranscript
        case agentHooksStatus
        case agentHooksInstall
        case agentUsage
        case agentSessions
        case agentBrief
        case automations
        case automationRuns
        case workspaceFileRead
        case workspaceRevisionFileRead
        case workspaceFileWrite
        case workspaceFileList
        case workspaceRefList
        case workspaceDiffManifestChunk
        case workspaceDiffFileChunk
        case workspaceReviewCommentList
        case workspaceReviewCommentUpsert
        case restoredSessions
        case savedPrompts
        case agentSessionSearch
        case listeningPorts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Device API result must contain exactly one payload."))
        }
        switch key {
        case .issuedAuthToken: self = .issuedAuthToken(try container.decode(SpacesDeviceIssuedAuthTokenResult.self, forKey: key))
        case .daemonStatus: self = .daemonStatus(try container.decode(TerminalServiceDaemonStatus.self, forKey: key))
        case .overview: self = .overview(try container.decode(SpacesDeviceOverviewPayload.self, forKey: key))
        case .terminalState: self = .terminalState(try container.decode(GhosttyRemoteSessionStatePayload.self, forKey: key))
        case .workspaceCreateOptions: self = .workspaceCreateOptions(try container.decode(SpacesDeviceWorkspaceCreateOptions.self, forKey: key))
        case .projectPreview: self = .projectPreview(try container.decode(SpacesDeviceProjectPreview.self, forKey: key))
        case .gitProjectPreview: self = .gitProjectPreview(try container.decode(SpacesDeviceGitProjectPreview.self, forKey: key))
        case .directorySuggestions: self = .directorySuggestions(try container.decode(SpacesDeviceDirectorySuggestions.self, forKey: key))
        case .mutation: self = .mutation(try container.decode(SpacesDeviceMutationResult.self, forKey: key))
        case .terminalLinkMetadata: self = .terminalLinkMetadata(try container.decode(SpacesDeviceTerminalLinkMetadata.self, forKey: key))
        case .terminalLinkChunk: self = .terminalLinkChunk(try container.decode(SpacesDeviceTerminalLinkChunk.self, forKey: key))
        case .terminalOutput: self = .terminalOutput(try container.decode(SpacesDeviceTerminalOutputResult.self, forKey: key))
        case .terminalTranscript: self = .terminalTranscript(try container.decode(SpacesDeviceTerminalTranscriptResult.self, forKey: key))
        case .agentHooksStatus: self = .agentHooksStatus(try container.decode(SpacesAgentHooksStatusPayload.self, forKey: key))
        case .agentHooksInstall: self = .agentHooksInstall(try container.decode(AgentHookInstallOutcome.self, forKey: key))
        case .agentUsage: self = .agentUsage(try container.decode(SpacesDeviceAgentUsageResult.self, forKey: key))
        case .agentSessions: self = .agentSessions(try container.decode(SpacesDeviceAgentSessionsResult.self, forKey: key))
        case .agentBrief: self = .agentBrief(try container.decode(SpacesDeviceAgentBriefResult.self, forKey: key))
        case .automations: self = .automations(try container.decode(SpacesDeviceAutomationsResult.self, forKey: key))
        case .automationRuns: self = .automationRuns(try container.decode(SpacesDeviceAutomationRunsResult.self, forKey: key))
        case .workspaceFileRead: self = .workspaceFileRead(try container.decode(SpacesDeviceWorkspaceFileReadResult.self, forKey: key))
        case .workspaceRevisionFileRead:
            self = .workspaceRevisionFileRead(try container.decode(SpacesDeviceWorkspaceRevisionFileReadResult.self, forKey: key))
        case .workspaceFileWrite: self = .workspaceFileWrite(try container.decode(SpacesDeviceWorkspaceFileWriteResult.self, forKey: key))
        case .workspaceFileList: self = .workspaceFileList(try container.decode(SpacesDeviceWorkspaceFileListResult.self, forKey: key))
        case .workspaceRefList: self = .workspaceRefList(try container.decode(SpacesDeviceWorkspaceRefListResult.self, forKey: key))
        case .workspaceDiffManifestChunk:
            self = .workspaceDiffManifestChunk(try container.decode(SpacesDeviceWorkspaceDiffManifestChunkResult.self, forKey: key))
        case .workspaceDiffFileChunk: self = .workspaceDiffFileChunk(try container.decode(SpacesDeviceWorkspaceDiffFileChunkResult.self, forKey: key))
        case .workspaceReviewCommentList:
            self = .workspaceReviewCommentList(try container.decode(SpacesDeviceWorkspaceReviewCommentListResult.self, forKey: key))
        case .workspaceReviewCommentUpsert:
            self = .workspaceReviewCommentUpsert(try container.decode(SpacesDeviceWorkspaceReviewCommentUpsertResult.self, forKey: key))
        case .restoredSessions: self = .restoredSessions(try container.decode(SpacesDeviceRestoredSessionsResult.self, forKey: key))
        case .savedPrompts: self = .savedPrompts(try container.decode(SpacesDeviceSavedPromptsResult.self, forKey: key))
        case .agentSessionSearch: self = .agentSessionSearch(try container.decode(SpacesDeviceAgentSessionSearchResult.self, forKey: key))
        case .listeningPorts: self = .listeningPorts(try container.decode(SpacesDeviceListeningPortsResult.self, forKey: key))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .issuedAuthToken(let payload): try container.encode(payload, forKey: .issuedAuthToken)
        case .daemonStatus(let payload): try container.encode(payload, forKey: .daemonStatus)
        case .overview(let payload): try container.encode(payload, forKey: .overview)
        case .terminalState(let payload): try container.encode(payload, forKey: .terminalState)
        case .workspaceCreateOptions(let payload): try container.encode(payload, forKey: .workspaceCreateOptions)
        case .projectPreview(let payload): try container.encode(payload, forKey: .projectPreview)
        case .gitProjectPreview(let payload): try container.encode(payload, forKey: .gitProjectPreview)
        case .directorySuggestions(let payload): try container.encode(payload, forKey: .directorySuggestions)
        case .mutation(let payload): try container.encode(payload, forKey: .mutation)
        case .terminalLinkMetadata(let payload): try container.encode(payload, forKey: .terminalLinkMetadata)
        case .terminalLinkChunk(let payload): try container.encode(payload, forKey: .terminalLinkChunk)
        case .terminalOutput(let payload): try container.encode(payload, forKey: .terminalOutput)
        case .terminalTranscript(let payload): try container.encode(payload, forKey: .terminalTranscript)
        case .agentHooksStatus(let payload): try container.encode(payload, forKey: .agentHooksStatus)
        case .agentHooksInstall(let payload): try container.encode(payload, forKey: .agentHooksInstall)
        case .agentUsage(let payload): try container.encode(payload, forKey: .agentUsage)
        case .agentSessions(let payload): try container.encode(payload, forKey: .agentSessions)
        case .agentBrief(let payload): try container.encode(payload, forKey: .agentBrief)
        case .automations(let payload): try container.encode(payload, forKey: .automations)
        case .automationRuns(let payload): try container.encode(payload, forKey: .automationRuns)
        case .workspaceFileRead(let payload): try container.encode(payload, forKey: .workspaceFileRead)
        case .workspaceRevisionFileRead(let payload): try container.encode(payload, forKey: .workspaceRevisionFileRead)
        case .workspaceFileWrite(let payload): try container.encode(payload, forKey: .workspaceFileWrite)
        case .workspaceFileList(let payload): try container.encode(payload, forKey: .workspaceFileList)
        case .workspaceRefList(let payload): try container.encode(payload, forKey: .workspaceRefList)
        case .workspaceDiffManifestChunk(let payload): try container.encode(payload, forKey: .workspaceDiffManifestChunk)
        case .workspaceDiffFileChunk(let payload): try container.encode(payload, forKey: .workspaceDiffFileChunk)
        case .workspaceReviewCommentList(let payload): try container.encode(payload, forKey: .workspaceReviewCommentList)
        case .workspaceReviewCommentUpsert(let payload): try container.encode(payload, forKey: .workspaceReviewCommentUpsert)
        case .restoredSessions(let payload): try container.encode(payload, forKey: .restoredSessions)
        case .savedPrompts(let payload): try container.encode(payload, forKey: .savedPrompts)
        case .agentSessionSearch(let payload): try container.encode(payload, forKey: .agentSessionSearch)
        case .listeningPorts(let payload): try container.encode(payload, forKey: .listeningPorts)
        }
    }
}

public struct SpacesDeviceAPIResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let message: String
    /// Machine-readable failure category. Nil on success and omitted from the wire when nil.
    public let errorCode: SpacesDeviceErrorCode?
    public let result: SpacesDeviceAPIResult?

    public init(ok: Bool, message: String, errorCode: SpacesDeviceErrorCode? = nil, result: SpacesDeviceAPIResult? = nil) {
        self.ok = ok
        self.message = message
        self.errorCode = errorCode
        self.result = result
    }

    public var overview: SpacesDeviceOverviewPayload? {
        switch result {
        case .overview(let overview): overview
        case .mutation(let payload): payload.overview
        default: nil
        }
    }

    /// The mutation's extra outcome, when it had one (see `SpacesDeviceMutationResult.notice`).
    public var mutationNotice: String? { if case .mutation(let payload) = result { payload.notice } else { nil } }

    /// Whether a conditional terminal stop terminated the session (see
    /// `SpacesDeviceMutationResult.terminatedTerminalSession`).
    public var terminatedTerminalSession: Bool? { if case .mutation(let payload) = result { payload.terminatedTerminalSession } else { nil } }

    /// Whether a created project's configuration came from its `spaces.yaml` (see
    /// `SpacesDeviceMutationResult.spacesYAMLImported`).
    public var spacesYAMLImported: Bool? { if case .mutation(let payload) = result { payload.spacesYAMLImported } else { nil } }

    public var issuedAuthToken: String? { if case .issuedAuthToken(let payload) = result { payload.authToken } else { nil } }

    public var daemonStatus: TerminalServiceDaemonStatus? { if case .daemonStatus(let payload) = result { payload } else { nil } }

    public var sessionState: GhosttyRemoteSessionStatePayload? { if case .terminalState(let payload) = result { payload } else { nil } }

    public var workspaceCreateOptions: SpacesDeviceWorkspaceCreateOptions? {
        if case .workspaceCreateOptions(let payload) = result { payload } else { nil }
    }

    public var projectPreview: SpacesDeviceProjectPreview? { if case .projectPreview(let payload) = result { payload } else { nil } }

    public var gitProjectPreview: SpacesDeviceGitProjectPreview? { if case .gitProjectPreview(let payload) = result { payload } else { nil } }

    public var directorySuggestions: SpacesDeviceDirectorySuggestions? {
        if case .directorySuggestions(let payload) = result { payload } else { nil }
    }

    public var projectID: String? { if case .mutation(let payload) = result { payload.projectID } else { nil } }

    public var workspaceID: String? { if case .mutation(let payload) = result { payload.workspaceID } else { nil } }

    public var sessionID: String? { if case .mutation(let payload) = result { payload.sessionID } else { nil } }

    public var launchedTerminalSession: SpacesDeviceTerminalSessionSummary? {
        if case .mutation(let payload) = result { payload.launchedTerminalSession } else { nil }
    }

    public var terminalLinkMetadata: SpacesDeviceTerminalLinkMetadata? {
        if case .terminalLinkMetadata(let payload) = result { payload } else { nil }
    }

    public var terminalLinkChunk: SpacesDeviceTerminalLinkChunk? { if case .terminalLinkChunk(let payload) = result { payload } else { nil } }

    public var terminalOutput: String? { if case .terminalOutput(let payload) = result { payload.text } else { nil } }

    public var terminalTranscript: SpacesDeviceTerminalTranscriptResult? {
        if case .terminalTranscript(let payload) = result { payload } else { nil }
    }

    public var agentHooksStatus: SpacesAgentHooksStatusPayload? { if case .agentHooksStatus(let payload) = result { payload } else { nil } }

    public var agentUsage: SpacesDeviceAgentUsageResult? { if case .agentUsage(let payload) = result { payload } else { nil } }
    public var agentHooksInstall: AgentHookInstallOutcome? { if case .agentHooksInstall(let payload) = result { payload } else { nil } }

    public var agentSessions: [SpacesDeviceAgentSessionRow]? { if case .agentSessions(let payload) = result { payload.rows } else { nil } }

    public var agentBrief: SpacesDeviceAgentBriefResult? { if case .agentBrief(let payload) = result { payload } else { nil } }

    public var automations: [TerminalServiceAutomationSummary]? { if case .automations(let payload) = result { payload.rows } else { nil } }

    public var automationRuns: [TerminalServiceAutomationRunSummary]? { if case .automationRuns(let payload) = result { payload.rows } else { nil } }

    public var workspaceFileRead: SpacesDeviceWorkspaceFileReadResult? { if case .workspaceFileRead(let payload) = result { payload } else { nil } }

    public var workspaceRevisionFileRead: SpacesDeviceWorkspaceRevisionFileReadResult? {
        if case .workspaceRevisionFileRead(let payload) = result { payload } else { nil }
    }

    public var workspaceFileWrite: SpacesDeviceWorkspaceFileWriteResult? {
        if case .workspaceFileWrite(let payload) = result { payload } else { nil }
    }

    public var workspaceFileList: SpacesDeviceWorkspaceFileListResult? { if case .workspaceFileList(let payload) = result { payload } else { nil } }

    public var workspaceRefList: SpacesDeviceWorkspaceRefListResult? { if case .workspaceRefList(let payload) = result { payload } else { nil } }

    public var workspaceDiffManifestChunk: SpacesDeviceWorkspaceDiffManifestChunkResult? {
        if case .workspaceDiffManifestChunk(let payload) = result { payload } else { nil }
    }

    public var workspaceDiffFileChunk: SpacesDeviceWorkspaceDiffFileChunkResult? {
        if case .workspaceDiffFileChunk(let payload) = result { payload } else { nil }
    }

    public var workspaceReviewCommentList: SpacesDeviceWorkspaceReviewCommentListResult? {
        if case .workspaceReviewCommentList(let payload) = result { payload } else { nil }
    }

    public var savedPrompts: SpacesDeviceSavedPromptsResult? { if case .savedPrompts(let payload) = result { payload } else { nil } }

    public var listeningPorts: SpacesDeviceListeningPortsResult? { if case .listeningPorts(let payload) = result { payload } else { nil } }

    public var agentSessionSearch: SpacesDeviceAgentSessionSearchResult? {
        if case .agentSessionSearch(let payload) = result { payload } else { nil }
    }

    public var workspaceReviewCommentUpsert: SpacesDeviceWorkspaceReviewCommentUpsertResult? {
        if case .workspaceReviewCommentUpsert(let payload) = result { payload } else { nil }
    }

    /// The captured-to-new session id map a `restoreSessions` answer carries.
    public var restoredSessions: [String: String]? {
        if case .restoredSessions(let payload) = result { payload.newSessionIDsByCapturedSessionID } else { nil }
    }

    /// Everything a `restoreSessions` answer reports: what came back, and what could not.
    public var restoredSessionsResult: SpacesDeviceRestoredSessionsResult? {
        if case .restoredSessions(let payload) = result { payload } else { nil }
    }
}

public enum SpacesDeviceAPICodec {
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    public static func encodeRequest(_ request: SpacesDeviceAPIRequest) throws -> Data { try encoder.encode(request) }

    public static func decodeRequest(_ data: Data) throws -> SpacesDeviceAPIRequest { try decoder.decode(SpacesDeviceAPIRequest.self, from: data) }

    public static func encodeResponse(_ response: SpacesDeviceAPIResponse) throws -> Data { try encoder.encode(response) }

    public static func encodeResponseLine(_ response: SpacesDeviceAPIResponse) throws -> Data {
        var data = try encodeResponse(response)
        data.append(0x0A)
        return data
    }

    public static func decodeResponse(_ data: Data) throws -> SpacesDeviceAPIResponse { try decoder.decode(SpacesDeviceAPIResponse.self, from: data) }
}
