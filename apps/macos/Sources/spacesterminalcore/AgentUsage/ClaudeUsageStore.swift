import Foundation

/// The last weekly-limit reading Claude Code reported to a Spaces-installed statusline command for each
/// account, kept in one small file under the profile so the daemon can read it without a round trip from the statusline
/// (which Claude Code runs after nearly every message) and so a daemon restart keeps it.
///
/// Claude Code hands its `rate_limits` to the statusline command on stdin, and only for Pro, Max and
/// Ultra accounts after the session's first reply, so there is no way to ask for a reading.
///
/// Every running session reports the limit as of its OWN last reply, and Claude Code redraws idle
/// sessions' status lines (resize, focus), so the most recent statusline run can carry a stale value.
/// Within one weekly window the used percentage only goes up, so the file keeps the highest reading for
/// the newest window seen: a later window replaces it, an earlier or lower reading is ignored. The rule
/// applies per account, because one device can run several accounts (separate `CLAUDE_CONFIG_DIR`s).
public struct ClaudeUsageStore: Sendable {
    public static let fileName = "claude-usage.json"

    private struct Stored: Codable, Equatable {
        let usedPercentage: Double
        let resetsAt: TimeInterval
        let recordedAt: TimeInterval
        let email: String
        let plan: String?
    }

    /// The file's contents, keyed by account uuid. A file in any other shape (an older format, or one
    /// that cannot be read) is treated as empty and replaced by the next record.
    private func load() -> [String: Stored] {
        guard let data = try? Data(contentsOf: fileURL), let stored = try? JSONDecoder().decode([String: Stored].self, from: data) else { return [:] }
        return stored
    }

    private struct StatuslineInput: Decodable {
        struct RateLimits: Decodable {
            struct Window: Decodable {
                let usedPercentage: Double
                let resetsAt: TimeInterval

                private enum CodingKeys: String, CodingKey {
                    case usedPercentage = "used_percentage"
                    case resetsAt = "resets_at"
                }
            }
            let sevenDay: Window?

            private enum CodingKeys: String, CodingKey { case sevenDay = "seven_day" }
        }
        let rateLimits: RateLimits?

        private enum CodingKeys: String, CodingKey { case rateLimits = "rate_limits" }
    }

    /// The directory holding `fileName`: `<profile root>/agent-usage`.
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public static func forCurrentProfile() throws -> ClaudeUsageStore {
        ClaudeUsageStore(
            directory: URL(fileURLWithPath: try SpacesProfile.current().rootDirectory, isDirectory: true).appendingPathComponent("agent-usage"))
    }

    private var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    /// Records the seven-day window found in a statusline payload for `account`. A payload without one (no
    /// subscription, no reply yet, a window Claude Code already dropped) records nothing and keeps the
    /// previous reading, which `readings(now:)` retires itself once its window has reset.
    ///
    /// Concurrent statusline runs can race between the read and the write; the next reply corrects it,
    /// so there is no locking.
    public func record(statuslineInput: Data, account: ClaudeAccount, now: Date) throws {
        guard let window = (try? JSONDecoder().decode(StatuslineInput.self, from: statuslineInput))?.rateLimits?.sevenDay else { return }
        var accounts = load()
        if let current = accounts[account.key] {
            if window.resetsAt < current.resetsAt { return }
            if window.resetsAt == current.resetsAt && window.usedPercentage < current.usedPercentage { return }
        }
        accounts[account.key] = Stored(
            usedPercentage: window.usedPercentage, resetsAt: window.resetsAt, recordedAt: now.timeIntervalSince1970, email: account.email,
            plan: account.plan)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(accounts).write(to: fileURL, options: .atomic)
    }

    /// One reading per recorded account, omitting any whose window has already reset: the percentage
    /// describes a window that no longer exists, and the next statusline run brings the new one.
    public func readings(now: Date) -> [AgentUsageReading] {
        load().compactMap { key, stored in
            let resetsAt = Date(timeIntervalSince1970: stored.resetsAt)
            guard resetsAt > now else { return nil }
            return AgentUsageReading(
                agent: .claudeCode, percentLeft: AgentUsageReading.percentLeft(usedPercent: stored.usedPercentage), resetsAt: resetsAt,
                asOf: Date(timeIntervalSince1970: stored.recordedAt), accountKey: key, accountEmail: stored.email, planType: stored.plan)
        }
    }
}
