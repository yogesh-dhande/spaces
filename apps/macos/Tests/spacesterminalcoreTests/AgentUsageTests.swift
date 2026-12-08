#if canImport(Darwin)
    import Foundation
    import Testing

    @testable import spacesterminalcore

    /// The weekly-limit readings: what Codex's `account/rateLimits/read` and Claude Code's statusline
    /// input are turned into, and how the daemon caches and retires them.
    @Suite struct AgentUsageTests {
        // MARK: - Fixtures

        /// A real `account/rateLimits/read` result (codex-cli 0.172.0, ChatGPT Pro Lite): the week is the
        /// `primary` window and `secondary` is null.
        private static var capturedCodexResult: [String: Any] {
            let json = """
                {"ordinaryUsageAllowed":true,"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,
                 "primary":{"usedPercent":88,"windowDurationMins":10080,"resetsAt":1796888272},"secondary":null,
                 "credits":{"hasCredits":false,"unlimited":false,"balance":"0"},"individualLimit":null,"spendControlReached":false,
                 "planType":"prolite","rateLimitReachedType":null},
                 "rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":88,"windowDurationMins":10080,"resetsAt":1796888272}}},
                 "rateLimitResetCredits":{"availableCount":1,"credits":[]},"accountId":"c742674c-047a-40c2-82b2-8b93932b3f91","rateLimitUpsell":null}
                """
            return try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        }

        /// The `rate_limits` shape in Claude Code's statusline documentation.
        private static let documentedStatuslineInput = Data(
            """
            {"session_id":"abc","model":{"display_name":"Opus"},"rate_limits":{
              "five_hour":{"used_percentage":23.5,"resets_at":1738425600},
              "seven_day":{"used_percentage":41.2,"resets_at":1738857600}}}
            """.utf8)

        private static func codexResult(primary: [String: Any]?, secondary: [String: Any]?) -> [String: Any] {
            var snapshot: [String: Any] = ["planType": "plus"]
            if let primary { snapshot["primary"] = primary }
            if let secondary { snapshot["secondary"] = secondary }
            return ["rateLimits": snapshot, "accountId": "account-1"]
        }

        private static let fetchTime = Date(timeIntervalSince1970: 1_796_700_000)

        // MARK: - Percent left

        @Test func percentLeftIsHundredMinusUsedRoundedAndClamped() {
            #expect(AgentUsageReading.percentLeft(usedPercent: 88) == 12)
            #expect(AgentUsageReading.percentLeft(usedPercent: 41.2) == 59)
            #expect(AgentUsageReading.percentLeft(usedPercent: 88.4) == 12)
            #expect(AgentUsageReading.percentLeft(usedPercent: 0) == 100)
            #expect(AgentUsageReading.percentLeft(usedPercent: 100) == 0)
            #expect(AgentUsageReading.percentLeft(usedPercent: 137) == 0)
            #expect(AgentUsageReading.percentLeft(usedPercent: -4) == 100)
        }

        // MARK: - Codex result

        @Test func capturedCodexResultBecomesAWeeklyReading() {
            let reading = CodexUsageReader.reading(fromRateLimitsResult: Self.capturedCodexResult, fetchedAt: Self.fetchTime)
            #expect(
                reading
                    == AgentUsageReading(
                        agent: .codex, percentLeft: 12, resetsAt: Date(timeIntervalSince1970: 1_796_888_272), asOf: Self.fetchTime,
                        accountKey: "c742674c-047a-40c2-82b2-8b93932b3f91", planType: "prolite"))
        }

        @Test func weeklyWindowIsChosenByDurationNotSlot() {
            let session: [String: Any] = ["usedPercent": 30, "windowDurationMins": 300, "resetsAt": 1_796_710_000]
            let week: [String: Any] = ["usedPercent": 64, "windowDurationMins": 10080, "resetsAt": 1_796_888_272]

            let weekInSecondary = CodexUsageReader.reading(
                fromRateLimitsResult: Self.codexResult(primary: session, secondary: week), fetchedAt: Self.fetchTime)
            let weekInPrimary = CodexUsageReader.reading(
                fromRateLimitsResult: Self.codexResult(primary: week, secondary: session), fetchedAt: Self.fetchTime)

            #expect(weekInSecondary?.percentLeft == 36)
            #expect(weekInPrimary?.percentLeft == 36)
        }

        @Test func noWeeklyWindowYieldsNoReading() {
            let session: [String: Any] = ["usedPercent": 30, "windowDurationMins": 300, "resetsAt": 1_796_710_000]
            let undated: [String: Any] = ["usedPercent": 30, "windowDurationMins": 10080]

            #expect(
                CodexUsageReader.reading(fromRateLimitsResult: Self.codexResult(primary: session, secondary: nil), fetchedAt: Self.fetchTime) == nil)
            #expect(
                CodexUsageReader.reading(fromRateLimitsResult: Self.codexResult(primary: undated, secondary: nil), fetchedAt: Self.fetchTime) == nil)
            #expect(CodexUsageReader.reading(fromRateLimitsResult: [:], fetchedAt: Self.fetchTime) == nil)
        }

        // MARK: - Codex reader

        private final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            init(_ value: Date) { self.value = value }
            var now: Date {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
            func advance(_ seconds: TimeInterval) {
                lock.lock()
                value = value.addingTimeInterval(seconds)
                lock.unlock()
            }
        }

        private func reader(_ codex: FakeCodexAppServer, clock: Clock, executable: String? = "/fake/codex") -> CodexUsageReader {
            CodexUsageReader(
                executablePath: { executable }, codexHome: URL(fileURLWithPath: NSTemporaryDirectory()), launcher: codex.launcher, now: { clock.now })
        }

        @Test func readerAsksCodexAndCachesTheAnswerForAMinute() {
            let codex = FakeCodexAppServer()
            codex.rateLimitsResult = Self.capturedCodexResult
            let clock = Clock(Self.fetchTime)
            let reader = reader(codex, clock: clock)

            let first = reader.reading()
            clock.advance(59)
            let second = reader.reading()
            #expect(first?.percentLeft == 12)
            #expect(first?.asOf == Self.fetchTime)
            #expect(second == first)
            #expect(codex.launchCount == 1)

            clock.advance(2)
            let third = reader.reading()
            #expect(codex.launchCount == 2)
            #expect(third?.asOf == Self.fetchTime.addingTimeInterval(61))
        }

        @Test func readerReportsNothingWhenCodexIsNotInstalledOrSignedOut() {
            let clock = Clock(Self.fetchTime)

            let missing = FakeCodexAppServer()
            missing.rateLimitsResult = Self.capturedCodexResult
            #expect(reader(missing, clock: clock, executable: nil).reading() == nil)
            #expect(missing.launchCount == 0)

            let signedOut = FakeCodexAppServer()
            #expect(reader(signedOut, clock: clock).reading() == nil)

            let broken = FakeCodexAppServer(behavior: .failsToLaunch("no such file"))
            #expect(reader(broken, clock: clock).reading() == nil)
        }

        @Test func readerCachesAMissingAnswerToo() {
            let codex = FakeCodexAppServer()
            let clock = Clock(Self.fetchTime)
            let reader = reader(codex, clock: clock)

            _ = reader.reading()
            _ = reader.reading()
            #expect(codex.launchCount == 1)
        }

        // MARK: - Claude store

        private func makeStore() -> (ClaudeUsageStore, URL) {
            let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("agent-usage-\(UUID().uuidString)")
            return (ClaudeUsageStore(directory: directory), directory)
        }

        @Test func documentedStatuslineInputBecomesAWeeklyClaudeReading() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)

            try store.record(statuslineInput: Self.documentedStatuslineInput, now: seen)

            let reading = store.reading(now: seen.addingTimeInterval(600))
            #expect(
                reading == AgentUsageReading(agent: .claudeCode, percentLeft: 59, resetsAt: Date(timeIntervalSince1970: 1_738_857_600), asOf: seen))
        }

        @Test func inputWithoutASevenDayWindowRecordsNothing() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let inputs = [
                #"{"session_id":"abc"}"#, #"{"rate_limits":{}}"#, #"{"rate_limits":{"five_hour":{"used_percentage":5,"resets_at":1738425600}}}"#,
                #"{"rate_limits":{"seven_day":{"used_percentage":null}}}"#, "not json", "",
            ]

            for input in inputs { try store.record(statuslineInput: Data(input.utf8), now: Date(timeIntervalSince1970: 1_738_500_000)) }

            #expect(store.reading(now: Date(timeIntervalSince1970: 1_738_500_001)) == nil)
        }

        @Test func aLaterInputWithoutTheWindowKeepsTheLastReading() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.documentedStatuslineInput, now: seen)

            try store.record(statuslineInput: Data(#"{"session_id":"abc"}"#.utf8), now: seen.addingTimeInterval(60))

            #expect(store.reading(now: seen.addingTimeInterval(120))?.asOf == seen)
        }

        @Test func aReadingWhoseWindowHasResetIsRetired() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            try store.record(statuslineInput: Self.documentedStatuslineInput, now: Date(timeIntervalSince1970: 1_738_500_000))

            #expect(store.reading(now: Date(timeIntervalSince1970: 1_738_857_601)) == nil)
        }

        private static func weekly(_ used: Int, resetsAt: Int) -> Data {
            Data(#"{"rate_limits":{"seven_day":{"used_percentage":\#(used),"resets_at":\#(resetsAt)}}}"#.utf8)
        }

        @Test func aLowerReadingForTheSameWindowKeepsTheHigherOne() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.weekly(73, resetsAt: 1_738_857_600), now: seen)

            try store.record(statuslineInput: Self.weekly(15, resetsAt: 1_738_857_600), now: seen.addingTimeInterval(60))

            let reading = store.reading(now: seen.addingTimeInterval(120))
            #expect(reading?.percentLeft == 27)
            #expect(reading?.asOf == seen)
        }

        @Test func aHigherOrEqualReadingForTheSameWindowReplacesIt() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.weekly(40, resetsAt: 1_738_857_600), now: seen)

            try store.record(statuslineInput: Self.weekly(50, resetsAt: 1_738_857_600), now: seen.addingTimeInterval(60))
            #expect(store.reading(now: seen.addingTimeInterval(61))?.percentLeft == 50)
            #expect(store.reading(now: seen.addingTimeInterval(61))?.asOf == seen.addingTimeInterval(60))

            try store.record(statuslineInput: Self.weekly(50, resetsAt: 1_738_857_600), now: seen.addingTimeInterval(120))
            #expect(store.reading(now: seen.addingTimeInterval(121))?.asOf == seen.addingTimeInterval(120))
        }

        @Test func aReadingForALaterResetStartsTheNewWindowEvenWhenLower() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.weekly(73, resetsAt: 1_738_857_600), now: seen)

            try store.record(statuslineInput: Self.weekly(2, resetsAt: 1_739_462_400), now: seen.addingTimeInterval(60))

            let reading = store.reading(now: seen.addingTimeInterval(120))
            #expect(reading?.percentLeft == 98)
            #expect(reading?.resetsAt == Date(timeIntervalSince1970: 1_739_462_400))
        }

        @Test func aReadingForAnEarlierResetIsIgnored() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.weekly(10, resetsAt: 1_739_462_400), now: seen)

            try store.record(statuslineInput: Self.weekly(90, resetsAt: 1_738_857_600), now: seen.addingTimeInterval(60))

            let reading = store.reading(now: seen.addingTimeInterval(120))
            #expect(reading?.percentLeft == 90)
            #expect(reading?.asOf == seen)
        }

        // MARK: - Service

        @Test func serviceListsEachAgentThatHasAReading() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.documentedStatuslineInput, now: seen)
            let codex = FakeCodexAppServer()
            codex.rateLimitsResult = Self.capturedCodexResult
            let clock = Clock(seen)
            let service = AgentUsageService(claudeStore: { store }, codex: reader(codex, clock: clock), now: { clock.now })

            #expect(service.readings().map(\.agent) == [.claudeCode, .codex])
        }
    }
#endif
