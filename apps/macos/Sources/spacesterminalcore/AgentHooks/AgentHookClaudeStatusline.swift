import Foundation

/// Idempotently installs the Spaces statusline command (`AgentStatuslineRelay`) as the `statusLine` of
/// Claude Code's `settings.json`, the same user-level file its hooks go in.
///
/// The user's own statusline command is never lost: a command that is not Spaces-owned is carried into
/// the Spaces command, and a Spaces-owned one is rewritten with the command it already carried, so
/// running the install twice yields byte-identical output. Other `statusLine` keys (`padding`,
/// `refreshInterval`) stay as the user set them. A `statusLine` of any type other than `command` is
/// refused rather than replaced, since there is nothing to chain to.
enum AgentHookClaudeStatusline {
    private static let key = "statusLine"

    /// Sets the Spaces statusline in `root`, the parsed settings file at `path`. It edits the parsed object
    /// rather than the file so `AgentHookJSONWriter.install` can apply it in the same write as the hooks:
    /// a settings file Spaces refuses to edit is then left untouched, not half installed.
    static func apply(to root: inout [String: Any], path: String, spacesExecutablePath: String) throws {
        var statusLine: [String: Any] = [:]
        var chainedCommand: String?
        if let existing = root[key], !(existing is NSNull) {
            guard let existing = existing as? [String: Any], existing["type"] as? String == "command", let command = existing["command"] as? String
            else { throw AgentHookJSONWriter.UnsupportedConfigShapeError(path: path, location: key) }
            statusLine = existing
            chainedCommand = AgentHookCommand.isSpacesOwned(command) ? AgentStatuslineRelay.chainedCommand(in: command) : command
        }
        statusLine["type"] = "command"
        statusLine["command"] = AgentStatuslineRelay.command(spacesExecutablePath: spacesExecutablePath, chainedCommand: chainedCommand)
        root[key] = statusLine
    }

    /// `.notInstalled` without a Spaces-owned statusline, `.current` when it is this build's command for
    /// `spacesExecutablePath`, `.outdated` otherwise (see `AgentHookJSONWriter.installState`).
    static func installState(fileURL: URL, spacesExecutablePath: String?, fileManager: FileManager) -> AgentHookInstallState {
        guard let root = try? AgentHookJSONWriter.loadRootObject(fileURL: fileURL, fileManager: fileManager),
            let command = (root[key] as? [String: Any])?["command"] as? String, AgentHookCommand.isSpacesOwned(command)
        else { return .notInstalled }
        guard AgentHookCommand.isCurrent(command), let spacesExecutablePath,
            AgentHookCommand.embeddedExecutablePath(in: command) == spacesExecutablePath
        else { return .outdated }
        return .current
    }
}
