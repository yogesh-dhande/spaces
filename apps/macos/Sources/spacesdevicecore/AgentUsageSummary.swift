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

/// One line of the usage display: a Claude Code device, or a Codex account.
public struct AgentUsageEntry: Sendable, Equatable, Identifiable {
    public let id: String
    public let agent: CodingAgent
    /// What names the line within its agent: the device for Claude Code (its readings are per device), the
    /// plan for Codex (its readings are per account).
    public let title: String
    /// The devices the reading came from, sorted. More than one only for a Codex account used on several devices.
    public let deviceNames: [String]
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
    /// Readings an agent reports with an account (Codex) merge across devices into one line listing every
    /// device, taking the freshest reading of the account. Readings without one (Claude Code) stay one
    /// line per device. Claude Code lines come first, then Codex, each in a stable order.
    public static func entries(from readings: [DeviceAgentUsageReading]) -> [AgentUsageEntry] {
        var entries: [AgentUsageEntry] = []
        var accountGroups: [String: [DeviceAgentUsageReading]] = [:]
        var accountOrder: [String] = []
        for item in readings {
            if let accountKey = item.reading.accountKey {
                let key = "\(item.reading.agent.rawValue):\(accountKey)"
                if accountGroups[key] == nil { accountOrder.append(key) }
                accountGroups[key, default: []].append(item)
            } else {
                let reading = item.reading
                entries.append(
                    AgentUsageEntry(
                        id: "\(reading.agent.rawValue):device:\(item.deviceID)", agent: reading.agent, title: item.deviceName,
                        deviceNames: [item.deviceName], percentLeft: reading.percentLeft, resetsAt: reading.resetsAt, asOf: reading.asOf))
            }
        }
        for key in accountOrder {
            guard let group = accountGroups[key], let freshest = group.max(by: { $0.reading.asOf < $1.reading.asOf })?.reading else { continue }
            entries.append(
                AgentUsageEntry(
                    id: "account:\(key)", agent: freshest.agent, title: planTitle(freshest.planType),
                    deviceNames: Array(Set(group.map(\.deviceName))).sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                    percentLeft: freshest.percentLeft, resetsAt: freshest.resetsAt, asOf: freshest.asOf))
        }
        return entries.sorted { lhs, rhs in
            if lhs.agent != rhs.agent { return lhs.agent == .claudeCode }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    /// A reading this low is shown in the warning color.
    public static let lowPercentLeft = 20

    public static func isLow(percentLeft: Int) -> Bool { percentLeft <= lowPercentLeft }

    /// "Pro plan" for `pro`, "Pro Lite plan" for `prolite`; "Account" when the agent does not say.
    public static func planTitle(_ planType: String?) -> String {
        guard let planType, !planType.isEmpty else { return "Account" }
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

    /// `detailText` with a Codex account's devices first ("MacBook Pro, devbox · resets Mon 8:00 AM"), so
    /// two accounts on the same plan stay apart where the devices are not shown on their own line.
    public static func detailTextWithDevices(for entry: AgentUsageEntry, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let detail = detailText(for: entry, locale: locale, timeZone: timeZone)
        guard entry.agent == .codex else { return detail }
        return "\(entry.deviceNames.joined(separator: ", ")) · \(detail)"
    }

    private static func format(_ date: Date, weekday: Bool, locale: Locale, timeZone: TimeZone) -> String {
        var style = Date.FormatStyle(locale: locale, timeZone: timeZone)
        if weekday { style = style.weekday(.abbreviated) }
        return date.formatted(style.hour().minute())
    }
}
