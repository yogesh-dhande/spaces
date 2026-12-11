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

        private static var capturedAccountResult: [String: Any] { [
            "account": ["type": "chatgpt", "email": "dev@example.com", "planType": "prolite", "workspaceName": NSNull()],
            "requiresOpenaiAuth": true,
        ] }

        private static let account = ClaudeAccount(key: "uuid-1", email: "one@example.com", plan: "Ultra")
        private static let otherAccount = ClaudeAccount(key: "uuid-2", email: "two@example.com", plan: nil)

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
            let reading = CodexUsageReader.reading(
                fromRateLimitsResult: Self.capturedCodexResult, accountResult: Self.capturedAccountResult, fetchedAt: Self.fetchTime)
            #expect(
                reading
                    == AgentUsageReading(
                        agent: .codex, percentLeft: 12, resetsAt: Date(timeIntervalSince1970: 1_796_888_272), asOf: Self.fetchTime,
                        accountKey: "c742674c-047a-40c2-82b2-8b93932b3f91", accountEmail: "dev@example.com",
                        planType: "prolite"))
        }

        @Test func weeklyWindowIsChosenByDurationNotSlot() {
            let session: [String: Any] = ["usedPercent": 30, "windowDurationMins": 300, "resetsAt": 1_796_710_000]
            let week: [String: Any] = ["usedPercent": 64, "windowDurationMins": 10080, "resetsAt": 1_796_888_272]

            let weekInSecondary = CodexUsageReader.reading(
                fromRateLimitsResult: Self.codexResult(primary: session, secondary: week), accountResult: Self.capturedAccountResult, fetchedAt: Self.fetchTime)
            let weekInPrimary = CodexUsageReader.reading(
                fromRateLimitsResult: Self.codexResult(primary: week, secondary: session), accountResult: Self.capturedAccountResult, fetchedAt: Self.fetchTime)

            #expect(weekInSecondary?.percentLeft == 36)
            #expect(weekInPrimary?.percentLeft == 36)
        }

        @Test func noWeeklyWindowYieldsNoReading() {
            let session: [String: Any] = ["usedPercent": 30, "windowDurationMins": 300, "resetsAt": 1_796_710_000]
            let undated: [String: Any] = ["usedPercent": 30, "windowDurationMins": 10080]

            #expect(
                CodexUsageReader.reading(
                    fromRateLimitsResult: Self.codexResult(primary: session, secondary: nil), accountResult: Self.capturedAccountResult,
                    fetchedAt: Self.fetchTime) == nil)
            #expect(
                CodexUsageReader.reading(
                    fromRateLimitsResult: Self.codexResult(primary: undated, secondary: nil), accountResult: Self.capturedAccountResult,
                    fetchedAt: Self.fetchTime) == nil)
            #expect(CodexUsageReader.reading(fromRateLimitsResult: [:], accountResult: Self.capturedAccountResult, fetchedAt: Self.fetchTime) == nil)
        }

        @Test func aReadingNeedsTheAccountsEmailAndId() {
            let noEmail: [String: Any] = ["account": ["type": "apiKey"]]
            var noAccountId = Self.capturedCodexResult
            noAccountId["accountId"] = nil
            #expect(
                CodexUsageReader.reading(fromRateLimitsResult: Self.capturedCodexResult, accountResult: noEmail, fetchedAt: Self.fetchTime) == nil)
            #expect(CodexUsageReader.reading(fromRateLimitsResult: Self.capturedCodexResult, accountResult: [:], fetchedAt: Self.fetchTime) == nil)
            #expect(
                CodexUsageReader.reading(fromRateLimitsResult: noAccountId, accountResult: Self.capturedAccountResult, fetchedAt: Self.fetchTime)
                    == nil)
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
            codex.accountResult = Self.capturedAccountResult
            let clock = Clock(Self.fetchTime)
            let reader = reader(codex, clock: clock)

            let first = reader.reading()
            clock.advance(59)
            let second = reader.reading()
            #expect(first?.percentLeft == 12)
            #expect(first?.accountEmail == "dev@example.com")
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
            missing.accountResult = Self.capturedAccountResult
            #expect(reader(missing, clock: clock, executable: nil).reading() == nil)
            #expect(missing.launchCount == 0)

            let signedOut = FakeCodexAppServer()
            #expect(reader(signedOut, clock: clock).reading() == nil)

            let noEmail = FakeCodexAppServer()
            noEmail.rateLimitsResult = Self.capturedCodexResult
            noEmail.accountResult = ["account": NSNull()]
            #expect(reader(noEmail, clock: clock).reading() == nil)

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

            try store.record(statuslineInput: Self.documentedStatuslineInput, account: Self.account, now: seen)

            let readings = store.readings(now: seen.addingTimeInterval(600))
            #expect(
                readings
                    == [
                        AgentUsageReading(
                            agent: .claudeCode, percentLeft: 59, resetsAt: Date(timeIntervalSince1970: 1_738_857_600), asOf: seen,
                            accountKey: "uuid-1", accountEmail: "one@example.com", planType: "Ultra")
                    ])
        }

        @Test func twoAccountsOnOneDeviceKeepTheirOwnReadings() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.weekly(73, resetsAt: 1_738_857_600), account: Self.account, now: seen)

            try store.record(statuslineInput: Self.weekly(10, resetsAt: 1_738_857_600), account: Self.otherAccount, now: seen.addingTimeInterval(60))

            let readings = store.readings(now: seen.addingTimeInterval(120)).sorted { $0.accountKey < $1.accountKey }
            #expect(readings.map(\.accountKey) == ["uuid-1", "uuid-2"])
            #expect(readings.map(\.percentLeft) == [27, 90])
            #expect(readings.map(\.planType) == ["Ultra", nil])
        }

        @Test func inputWithoutASevenDayWindowRecordsNothing() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let inputs = [
                #"{"session_id":"abc"}"#, #"{"rate_limits":{}}"#, #"{"rate_limits":{"five_hour":{"used_percentage":5,"resets_at":1738425600}}}"#,
                #"{"rate_limits":{"seven_day":{"used_percentage":null}}}"#, "not json", "",
            ]

            for input in inputs {
                try store.record(statuslineInput: Data(input.utf8), account: Self.account, now: Date(timeIntervalSince1970: 1_738_500_000))
            }

            #expect(store.readings(now: Date(timeIntervalSince1970: 1_738_500_001)).isEmpty)
        }

        @Test func aLaterInputWithoutTheWindowKeepsTheLastReading() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.documentedStatuslineInput, account: Self.account, now: seen)

            try store.record(statuslineInput: Data(#"{"session_id":"abc"}"#.utf8), account: Self.account, now: seen.addingTimeInterval(60))

            #expect(store.readings(now: seen.addingTimeInterval(120)).map(\.asOf) == [seen])
        }

        @Test func aReadingWhoseWindowHasResetIsRetired() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            try store.record(
                statuslineInput: Self.documentedStatuslineInput, account: Self.account, now: Date(timeIntervalSince1970: 1_738_500_000))

            #expect(store.readings(now: Date(timeIntervalSince1970: 1_738_857_601)).isEmpty)
        }

        @Test func aFileInTheOlderSingleReadingFormatIsReplacedByTheNextRecord() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(#"{"usedPercentage":99,"resetsAt":1738857600,"recordedAt":1738500000}"#.utf8)
                .write(to: directory.appendingPathComponent(ClaudeUsageStore.fileName))
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            #expect(store.readings(now: seen).isEmpty)

            try store.record(statuslineInput: Self.weekly(10, resetsAt: 1_738_857_600), account: Self.account, now: seen)

            #expect(store.readings(now: seen).map(\.percentLeft) == [90])
        }

        private static func weekly(_ used: Int, resetsAt: Int) -> Data {
            Data(#"{"rate_limits":{"seven_day":{"used_percentage":\#(used),"resets_at":\#(resetsAt)}}}"#.utf8)
        }

        @Test func aLowerReadingForTheSameWindowKeepsTheHigherOne() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.weekly(73, resetsAt: 1_738_857_600), account: Self.account, now: seen)

            try store.record(statuslineInput: Self.weekly(15, resetsAt: 1_738_857_600), account: Self.account, now: seen.addingTimeInterval(60))

            let readings = store.readings(now: seen.addingTimeInterval(120))
            #expect(readings.map(\.percentLeft) == [27])
            #expect(readings.map(\.asOf) == [seen])
        }

        @Test func aHigherOrEqualReadingForTheSameWindowReplacesIt() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.weekly(40, resetsAt: 1_738_857_600), account: Self.account, now: seen)

            try store.record(statuslineInput: Self.weekly(50, resetsAt: 1_738_857_600), account: Self.account, now: seen.addingTimeInterval(60))
            #expect(store.readings(now: seen.addingTimeInterval(61)).map(\.percentLeft) == [50])
            #expect(store.readings(now: seen.addingTimeInterval(61)).map(\.asOf) == [seen.addingTimeInterval(60)])

            try store.record(statuslineInput: Self.weekly(50, resetsAt: 1_738_857_600), account: Self.account, now: seen.addingTimeInterval(120))
            #expect(store.readings(now: seen.addingTimeInterval(121)).map(\.asOf) == [seen.addingTimeInterval(120)])
        }

        @Test func aReadingForALaterResetStartsTheNewWindowEvenWhenLower() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.weekly(73, resetsAt: 1_738_857_600), account: Self.account, now: seen)

            try store.record(statuslineInput: Self.weekly(2, resetsAt: 1_739_462_400), account: Self.account, now: seen.addingTimeInterval(60))

            let readings = store.readings(now: seen.addingTimeInterval(120))
            #expect(readings.map(\.percentLeft) == [98])
            #expect(readings.map(\.resetsAt) == [Date(timeIntervalSince1970: 1_739_462_400)])
        }

        @Test func aReadingForAnEarlierResetIsIgnored() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.weekly(10, resetsAt: 1_739_462_400), account: Self.account, now: seen)

            try store.record(statuslineInput: Self.weekly(90, resetsAt: 1_738_857_600), account: Self.account, now: seen.addingTimeInterval(60))

            let readings = store.readings(now: seen.addingTimeInterval(120))
            #expect(readings.map(\.percentLeft) == [90])
            #expect(readings.map(\.asOf) == [seen])
        }

        // MARK: - Claude account

        private func configHome(_ files: [String: String]) throws -> URL {
            let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("claude-home-\(UUID().uuidString)")
            for (path, contents) in files {
                let url = root.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(contents.utf8).write(to: url)
            }
            return root
        }

        private static let configJSON = """
            {"numStartups":3,"oauthAccount":{"accountUuid":"uuid-1","emailAddress":"one@example.com","planDisplayName":"Ultra","organizationName":"x"}}
            """

        @Test func theAccountComesFromTheConfigDirectoryWhenSetAndTheHomeFileWhenNot() throws {
            let home = try configHome([
                ".claude.json": Self.configJSON.replacingOccurrences(of: "uuid-1", with: "home"),
                "alt/.claude.json": Self.configJSON.replacingOccurrences(of: "uuid-1", with: "alt"),
            ])
            defer { try? FileManager.default.removeItem(at: home) }

            let viaDirectory = ClaudeAccount.load(environment: ["CLAUDE_CONFIG_DIR": home.appendingPathComponent("alt").path], home: home)
            let viaHome = ClaudeAccount.load(environment: [:], home: home)

            #expect(viaDirectory == ClaudeAccount(key: "alt", email: "one@example.com", plan: "Ultra"))
            #expect(viaHome == ClaudeAccount(key: "home", email: "one@example.com", plan: "Ultra"))
        }

        @Test func aConfigWithoutAUsableAccountYieldsNoAccount() throws {
            let home = try configHome([
                "none/.claude.json": #"{"numStartups":3}"#,
                "nouuid/.claude.json": #"{"oauthAccount":{"emailAddress":"a@example.com"}}"#,
                "noemail/.claude.json": #"{"oauthAccount":{"accountUuid":"u"}}"#,
                "broken/.claude.json": "not json",
            ])
            defer { try? FileManager.default.removeItem(at: home) }

            for name in ["none", "nouuid", "noemail", "broken", "missing"] {
                #expect(ClaudeAccount.load(environment: ["CLAUDE_CONFIG_DIR": home.appendingPathComponent(name).path], home: home) == nil)
            }
        }

        // MARK: - Service

        @Test func serviceListsEachAgentThatHasAReading() throws {
            let (store, directory) = makeStore()
            defer { try? FileManager.default.removeItem(at: directory) }
            let seen = Date(timeIntervalSince1970: 1_738_500_000)
            try store.record(statuslineInput: Self.documentedStatuslineInput, account: Self.account, now: seen)
            let codex = FakeCodexAppServer()
            codex.rateLimitsResult = Self.capturedCodexResult
            codex.accountResult = Self.capturedAccountResult
            let clock = Clock(seen)
            let service = AgentUsageService(claudeStore: { store }, codex: reader(codex, clock: clock), now: { clock.now })

            #expect(service.readings().map(\.agent) == [.claudeCode, .codex])
        }
    }
#endif
