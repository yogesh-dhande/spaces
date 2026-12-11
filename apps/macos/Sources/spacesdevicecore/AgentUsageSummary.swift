import Foundation
import spacesterminalcore

/// One device's weekly-limit reading, tagged with the device that reported it.
public struct DeviceAgentUsageReading: Sendable, Equatable {
    public let deviceID: String
    public let deviceName: String
    public let reading: AgentUsageReading

    public init(deviceID: String, deviceName: String, reading: AgentUsageReading) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.reading = reading
    }
}

/// One line of the usage display: one account of one agent, whatever devices it was read on.
public struct AgentUsageEntry: Sendable, Equatable, Identifiable {
    public let id: String
    public let agent: CodingAgent
    public let accountEmail: String
    /// The plan as a title ("Ultra plan"), nil when the agent does not report one.
    public let planTitle: String?
    public let percentLeft: Int
    public let resetsAt: Date
    public let asOf: Date

    /// Claude Code reports its limit only after a reply, so its reading is as old as that reply and says so.
    /// Codex is read live, so its time would only repeat "now".
    public var showsAsOf: Bool { agent == .claudeCode }

    /// When the week-to-date pace exhausts the limit, or nil when it would last past the reset or no pace
    /// exists (nothing used yet, nothing left, or no time elapsed). The pace is measured to the reading's
    /// own `asOf`, not to now: a Claude Code reading can be hours old, and the time since is unobserved.
    public var runsOutAt: Date? {
        let windowStart = resetsAt.addingTimeInterval(-AgentUsageSummary.windowSeconds)
        let elapsed = asOf.timeIntervalSince(windowStart)
        let used = Double(100 - percentLeft)
        guard percentLeft > 0, used > 0, elapsed > 0 else { return nil }
        let runOut = asOf.addingTimeInterval(Double(percentLeft) / (used / elapsed))
        return runOut < resetsAt ? runOut : nil
    }

    /// The percent left an even pace would leave: a straight line from 100 at the window's start to 0 at
    /// the reset. Measured at the reading's own `asOf` for the same reason as `runsOutAt`, so the bar's
    /// fill and its marker describe the same moment.
    public var evenPacePercentLeft: Double {
        let windowStart = resetsAt.addingTimeInterval(-AgentUsageSummary.windowSeconds)
        let elapsed = asOf.timeIntervalSince(windowStart)
        return min(max(100 * (1 - elapsed / AgentUsageSummary.windowSeconds), 0), 100)
    }
}

/// Folds each device's readings into the lines a client shows, and derives what the sidebar summarizes.
public enum AgentUsageSummary {
    /// One line per agent and account. Readings of the same account from several devices merge into the
    /// one from the newest window (latest reset) with the highest use: within a window the used share
    /// only grows, so the highest reading is the truest, and a stale device cannot pull it back. Claude
    /// Code lines come first, then Codex, each by email.
    public static func entries(from readings: [DeviceAgentUsageReading]) -> [AgentUsageEntry] {
        var groups: [String: AgentUsageReading] = [:]
        for item in readings.map(\.reading) {
            let key = "\(item.agent.rawValue):\(item.accountKey)"
            if let current = groups[key], !supersedes(item, current) { continue }
            groups[key] = item
        }
        return groups.map { key, reading in
            AgentUsageEntry(
                id: key, agent: reading.agent, accountEmail: reading.accountEmail, planTitle: planTitle(reading.planType),
                percentLeft: reading.percentLeft, resetsAt: reading.resetsAt, asOf: reading.asOf)
        }.sorted { lhs, rhs in
            if lhs.agent != rhs.agent { return lhs.agent == .claudeCode }
            let order = lhs.accountEmail.localizedStandardCompare(rhs.accountEmail)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }

    /// Whether `candidate` is the truer reading of its account than `current`: a later window wins, within
    /// one window the lower percent left (higher use) does, and for equal readings the later `asOf` does,
    /// since `asOf` anchors the pace tick and the run-out estimate and must not depend on arrival order.
    private static func supersedes(_ candidate: AgentUsageReading, _ current: AgentUsageReading) -> Bool {
        if candidate.resetsAt != current.resetsAt { return candidate.resetsAt > current.resetsAt }
        if candidate.percentLeft != current.percentLeft { return candidate.percentLeft < current.percentLeft }
        return candidate.asOf > current.asOf
    }

    /// A reading this low is shown in the warning color.
    public static let lowPercentLeft = 20

    public static func isLow(percentLeft: Int) -> Bool { percentLeft <= lowPercentLeft }

    /// "Pro plan" for `pro`, "Pro Lite plan" for `prolite`, "Ultra plan" for "Ultra"; nil when the agent does not say.
    public static func planTitle(_ planType: String?) -> String? {
        guard let planType, !planType.isEmpty else { return nil }
        let name = planType.lowercased() == "prolite" ? "Pro Lite" : planType.prefix(1).uppercased() + planType.dropFirst()
        return "\(name) plan"
    }

    /// The weekly window is always seven days.
    static let windowSeconds: TimeInterval = 7 * 86_400

    /// "Even pace: 14% left", the figure the bar's marker stands for.
    public static func evenPaceText(for entry: AgentUsageEntry) -> String {
        "Even pace: \(Int(entry.evenPacePercentLeft.rounded()))% left"
    }

    /// "runs out ~Thu 3:00 PM" when the pace exhausts the limit before the reset, else nil.
    public static func runsOutText(for entry: AgentUsageEntry, locale: Locale = .current, timeZone: TimeZone = .current) -> String? {
        entry.runsOutAt.map { "runs out ~\(format($0, weekday: true, locale: locale, timeZone: timeZone))" }
    }

    /// "runs out ~Thu 3:00 PM · resets Thu 9:00 AM · as of 2:14 PM": the run-out estimate when there is
    /// one, the reset, and for a reading that carries its age that age. Times are in the viewer's time
    /// zone; a weekly window always resets within seven days, so a weekday is enough. `includesRunsOut`
    /// false leaves the estimate to a caller that lays it out on its own line.
    public static func detailText(for entry: AgentUsageEntry, includesRunsOut: Bool = true, locale: Locale = .current, timeZone: TimeZone = .current)
        -> String
    {
        var parts: [String] = []
        if includesRunsOut, let runsOut = runsOutText(for: entry, locale: locale, timeZone: timeZone) { parts.append(runsOut) }
        parts.append("resets \(format(entry.resetsAt, weekday: true, locale: locale, timeZone: timeZone))")
        if entry.showsAsOf { parts.append("as of \(format(entry.asOf, weekday: false, locale: locale, timeZone: timeZone))") }
        return parts.joined(separator: " · ")
    }

    /// `detailText` with the plan first when there is one ("Ultra plan · resets Fri 12:00 PM · as of 9:46 PM"),
    /// for a client that has no separate line for it.
    public static func detailTextWithPlan(for entry: AgentUsageEntry, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let detail = detailText(for: entry, locale: locale, timeZone: timeZone)
        guard let planTitle = entry.planTitle else { return detail }
        return "\(planTitle) · \(detail)"
    }

    private static func format(_ date: Date, weekday: Bool, locale: Locale, timeZone: TimeZone) -> String {
        var style = Date.FormatStyle(locale: locale, timeZone: timeZone)
        if weekday { style = style.weekday(.abbreviated) }
        return date.formatted(style.hour().minute())
    }
}
