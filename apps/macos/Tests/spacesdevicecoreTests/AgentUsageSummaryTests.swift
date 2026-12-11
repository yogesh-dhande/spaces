import Foundation
import Testing
import spacesterminalcore

@testable import spacesdevicecore

@Suite struct AgentUsageSummaryTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func reading(
        _ agent: CodingAgent, device: String, account: String, email: String? = nil, percent: Int, asOf: Date? = nil, resetsAt: Date? = nil,
        plan: String? = "Pro"
    ) -> DeviceAgentUsageReading {
        DeviceAgentUsageReading(
            deviceID: device, deviceName: device,
            reading: AgentUsageReading(
                agent: agent, percentLeft: percent, resetsAt: resetsAt ?? now.addingTimeInterval(86_400), asOf: asOf ?? now, accountKey: account,
                accountEmail: email ?? "\(account)@example.com", planType: plan))
    }

    @Test func anAccountOnTwoDevicesShowsOnceWithTheHighestUseOfTheWindow() {
        for agent in [CodingAgent.claudeCode, .codex] {
            let entries = AgentUsageSummary.entries(from: [
                reading(agent, device: "devbox", account: "acct-1", percent: 40, asOf: now.addingTimeInterval(30)),
                reading(agent, device: "MacBook Pro", account: "acct-1", percent: 78, asOf: now),
            ])
            #expect(entries.count == 1)
            // The older reading wins because it reports more used; the line shows that reading's time.
            #expect(entries[0].percentLeft == 40)
            #expect(entries[0].asOf == now.addingTimeInterval(30))
            #expect(entries[0].id == "\(agent.rawValue):acct-1")
        }
    }

    @Test func equalReadingsFromTwoDevicesCarryTheLaterAsOfInEitherOrder() {
        let early = reading(.claudeCode, device: "a", account: "acct-1", percent: 40, asOf: now)
        let late = reading(.claudeCode, device: "b", account: "acct-1", percent: 40, asOf: now.addingTimeInterval(600))
        #expect(AgentUsageSummary.entries(from: [early, late]).map(\.asOf) == [late.reading.asOf])
        #expect(AgentUsageSummary.entries(from: [late, early]).map(\.asOf) == [late.reading.asOf])
    }

    @Test func aLaterWindowWinsEvenWhenItsUseIsLower() {
        let entries = AgentUsageSummary.entries(from: [
            reading(.codex, device: "a", account: "acct-1", percent: 5, resetsAt: now.addingTimeInterval(86_400)),
            reading(.codex, device: "b", account: "acct-1", percent: 95, resetsAt: now.addingTimeInterval(86_400 * 8)),
        ])
        #expect(entries.map(\.percentLeft) == [95])
    }

    @Test func differentAccountsStaySeparateEvenOnTheSameDevice() {
        let entries = AgentUsageSummary.entries(from: [
            reading(.claudeCode, device: "devbox", account: "acct-1", percent: 80), reading(.claudeCode, device: "devbox", account: "acct-2", percent: 40),
        ])
        #expect(entries.count == 2)
    }

    @Test func claudeListsFirstThenCodexEachByEmail() {
        let entries = AgentUsageSummary.entries(from: [
            reading(.codex, device: "devbox", account: "x", email: "a@example.com", percent: 88),
            reading(.claudeCode, device: "d", account: "y", email: "zed@example.com", percent: 18),
            reading(.claudeCode, device: "d", account: "z", email: "amy@example.com", percent: 64),
        ])
        #expect(entries.map(\.agent) == [.claudeCode, .claudeCode, .codex])
        #expect(entries.map(\.accountEmail) == ["amy@example.com", "zed@example.com", "a@example.com"])
    }

    @Test func claudeDetailCarriesItsAgeAndCodexDoesNot() throws {
        let locale = Locale(identifier: "en_US")
        let zone = try #require(TimeZone(identifier: "UTC"))
        let midnightUTC: TimeInterval = 1_799_971_200
        let resets = Date(timeIntervalSince1970: midnightUTC + 9 * 3_600)
        let asOf = resets.addingTimeInterval(-3_600 * 5)
        let claudeEntry = AgentUsageEntry(
            id: "c", agent: .claudeCode, accountEmail: "a@example.com", planTitle: nil, percentLeft: 18, resetsAt: resets, asOf: asOf)
        let codexEntry = AgentUsageEntry(
            id: "x", agent: .codex, accountEmail: "a@example.com", planTitle: nil, percentLeft: 88, resetsAt: resets, asOf: asOf)
        let claudeText = AgentUsageSummary.detailText(for: claudeEntry, locale: locale, timeZone: zone)
        let codexText = AgentUsageSummary.detailText(for: codexEntry, locale: locale, timeZone: zone)
        #expect(claudeText.hasPrefix("resets "))
        #expect(claudeText.contains("9:00"))
        #expect(claudeText.contains(" · as of 4:00"))
        #expect(!codexText.contains("as of"))
        #expect(codexText.hasPrefix("resets "))
    }

    @Test func detailTextLeadsWithThePlanWhenThereIsOne() throws {
        let locale = Locale(identifier: "en_US")
        let zone = try #require(TimeZone(identifier: "UTC"))
        let entries = AgentUsageSummary.entries(from: [
            reading(.claudeCode, device: "d", account: "a", email: "a@example.com", percent: 40, plan: "Ultra"),
            reading(.codex, device: "d", account: "b", email: "b@example.com", percent: 40, plan: nil),
        ])
        #expect(entries[0].planTitle == "Ultra plan")
        #expect(entries[1].planTitle == nil)
        #expect(AgentUsageSummary.detailTextWithPlan(for: entries[0], locale: locale, timeZone: zone).hasPrefix("Ultra plan · resets "))
        #expect(AgentUsageSummary.detailTextWithPlan(for: entries[1], locale: locale, timeZone: zone).hasPrefix("resets "))
    }

    // MARK: - Run-out estimate

    /// A Friday 09:00 UTC reset.
    private let resets = Date(timeIntervalSince1970: 1_799_971_200 + 9 * 3_600)
    private let day: TimeInterval = 86_400

    private func entry(agent: CodingAgent = .claudeCode, percentLeft: Int, asOf: Date) -> AgentUsageEntry {
        AgentUsageEntry(id: "e", agent: agent, accountEmail: "t@example.com", planTitle: nil, percentLeft: percentLeft, resetsAt: resets, asOf: asOf)
    }

    @Test func paceThatExhaustsTheLimitBeforeTheResetGivesAnEstimate() {
        // Halfway through the window with 75% used: the remaining 25% lasts another 28 hours.
        let asOf = resets.addingTimeInterval(-3.5 * day)
        #expect(entry(percentLeft: 25, asOf: asOf).runsOutAt == asOf.addingTimeInterval(28 * 3_600))
    }

    @Test func paceThatLastsPastTheResetGivesNoEstimate() {
        let asOf = resets.addingTimeInterval(-3.5 * day)
        #expect(entry(percentLeft: 70, asOf: asOf).runsOutAt == nil)
    }

    @Test func theEstimateIsMeasuredFromTheReadingNotFromNow() {
        // A reading taken a day into the window, however old it is now, projects from that moment.
        let asOf = resets.addingTimeInterval(-6 * day)
        #expect(entry(percentLeft: 50, asOf: asOf).runsOutAt == asOf.addingTimeInterval(1 * day))
    }

    @Test func nothingUsedOrNothingLeftGivesNoEstimate() {
        let asOf = resets.addingTimeInterval(-3.5 * day)
        #expect(entry(percentLeft: 100, asOf: asOf).runsOutAt == nil)
        #expect(entry(percentLeft: 0, asOf: asOf).runsOutAt == nil)
    }

    // MARK: - Even pace

    @Test func evenPaceMidWindowIsTheStraightLineOverSevenDays() {
        // Two days into the window leaves 5 of 7 days.
        let asOf = resets.addingTimeInterval(-5 * day)
        #expect(abs(entry(percentLeft: 50, asOf: asOf).evenPacePercentLeft - 100 * 5 / 7) < 0.001)
    }

    @Test func evenPaceIsMeasuredAtTheReadingNotAtNow() {
        // The entry carries no notion of now: an old reading keeps the pace of its own moment.
        let asOf = resets.addingTimeInterval(-3.5 * day)
        #expect(abs(entry(percentLeft: 90, asOf: asOf).evenPacePercentLeft - 50) < 0.001)
    }

    @Test func evenPaceIsClampedAtTheWindowEdges() {
        #expect(entry(percentLeft: 100, asOf: resets.addingTimeInterval(-8 * day)).evenPacePercentLeft == 100)
        #expect(entry(percentLeft: 100, asOf: resets.addingTimeInterval(-7 * day)).evenPacePercentLeft == 100)
        #expect(entry(percentLeft: 0, asOf: resets).evenPacePercentLeft == 0)
        #expect(entry(percentLeft: 0, asOf: resets.addingTimeInterval(day)).evenPacePercentLeft == 0)
    }

    @Test func evenPaceTextRoundsToAWholePercent() {
        let asOf = resets.addingTimeInterval(-5 * day)
        #expect(AgentUsageSummary.evenPaceText(for: entry(percentLeft: 50, asOf: asOf)) == "Even pace: 71% left")
    }

    @Test func detailTextLeadsWithTheEstimateForBothAgents() throws {
        let locale = Locale(identifier: "en_US")
        let zone = try #require(TimeZone(identifier: "UTC"))
        let asOf = resets.addingTimeInterval(-3.5 * day)
        func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }
        let claudeEntry = entry(percentLeft: 25, asOf: asOf)
        let codexEntry = entry(agent: .codex, percentLeft: 25, asOf: asOf)
        #expect(
            plain(AgentUsageSummary.detailText(for: claudeEntry, locale: locale, timeZone: zone))
                == "runs out ~Wed 1:00 AM · resets Fri 9:00 AM · as of 9:00 PM")
        #expect(
            plain(AgentUsageSummary.detailText(for: codexEntry, locale: locale, timeZone: zone))
                == "runs out ~Wed 1:00 AM · resets Fri 9:00 AM")
        #expect(
            plain(AgentUsageSummary.detailText(for: claudeEntry, includesRunsOut: false, locale: locale, timeZone: zone))
                == "resets Fri 9:00 AM · as of 9:00 PM")
        #expect(
            plain(AgentUsageSummary.detailText(for: entry(percentLeft: 70, asOf: asOf), locale: locale, timeZone: zone))
                == "resets Fri 9:00 AM · as of 9:00 PM")
    }

    @Test func planTitlesNameThePlan() {
        #expect(AgentUsageSummary.planTitle("pro") == "Pro plan")
        #expect(AgentUsageSummary.planTitle("prolite") == "Pro Lite plan")
        #expect(AgentUsageSummary.planTitle("Ultra") == "Ultra plan")
        #expect(AgentUsageSummary.planTitle(nil) == nil)
    }
}
