import Foundation

/// How much of one coding agent's weekly subscription limit a device last saw left for one account, and
/// when the window resets. Each device's daemon reports its own readings; the same account on two
/// devices shows up twice, which is what `accountKey` lets a client merge.
public struct AgentUsageReading: Codable, Sendable, Equatable {
    public let agent: CodingAgent
    /// Share of the weekly limit still available, 0...100.
    public let percentLeft: Int
    /// When the weekly window resets.
    public let resetsAt: Date
    /// When the reading was taken: the agent's own report time for Claude Code, the fetch time for Codex.
    public let asOf: Date
    /// Identifies the subscription account (Codex's account id, Claude Code's account uuid), so a client
    /// can fold readings of the same account across devices.
    public let accountKey: String
    /// What names the account to a person.
    public let accountEmail: String
    /// The subscription plan when the agent reports it (for example `prolite`, or Claude's "Ultra").
    public let planType: String?

    public init(
        agent: CodingAgent, percentLeft: Int, resetsAt: Date, asOf: Date, accountKey: String, accountEmail: String, planType: String? = nil
    ) {
        self.agent = agent
        self.percentLeft = percentLeft
        self.resetsAt = resetsAt
        self.asOf = asOf
        self.accountKey = accountKey
        self.accountEmail = accountEmail
        self.planType = planType
    }

    /// `100 - used`, rounded to the nearest percent and clamped: agents report usage above 100 once a
    /// limit is exceeded, and a client must never show a negative or over-full meter.
    public static func percentLeft(usedPercent: Double) -> Int {
        guard usedPercent.isFinite else { return 0 }
        return min(100, max(0, Int((100 - usedPercent).rounded())))
    }
}
