import Foundation

/// This device's agent usage readings: Claude Code's from the statusline file, Codex's from Codex itself.
public final class AgentUsageService: Sendable {
    /// The service every daemon request answers from, so the Codex cache is shared across requests.
    public static let shared = AgentUsageService(
        claudeStore: { try? ClaudeUsageStore.forCurrentProfile() }, codex: CodexUsageReader(), now: { Date() })

    private let claudeStore: @Sendable () -> ClaudeUsageStore?
    private let codex: CodexUsageReader
    private let now: @Sendable () -> Date

    public init(claudeStore: @escaping @Sendable () -> ClaudeUsageStore?, codex: CodexUsageReader, now: @escaping @Sendable () -> Date) {
        self.claudeStore = claudeStore
        self.codex = codex
        self.now = now
    }

    public func readings() -> [AgentUsageReading] { (claudeStore()?.readings(now: now()) ?? []) + [codex.reading()].compactMap { $0 } }
}
