import Foundation

/// Reads Codex's weekly limit and the account it belongs to by asking Codex itself (`codex app-server`,
/// `account/rateLimits/read` and `account/read`), so Spaces never reads, refreshes or sends Codex's sign-in credentials.
///
/// Every read starts a server process, so the answer is cached for `cacheSeconds`, a missing answer
/// included: a machine without Codex, or one not signed in, is asked once a minute rather than once per
/// client poll.
public final class CodexUsageReader: @unchecked Sendable {
    public static let weeklyWindowMinutes = 10080
    static let cacheSeconds: TimeInterval = 60
    static let readTimeoutSeconds: TimeInterval = 10

    private let executablePath: @Sendable () -> String?
    private let codexHome: URL
    private let launcher: AgentHookCodexAppServer.Launcher
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var cached: (fetchedAt: Date, reading: AgentUsageReading?)?

    /// Reads the Codex found by the same lookup hook installs use, against the account's `~/.codex`.
    public convenience init() {
        let home = AgentHookInstaller.defaultHome()
        self.init(
            executablePath: { AgentHookInstaller.executablePath(for: .codex, home: home) },
            codexHome: CodingAgent.codex.configDirectoryURL(home: home), launcher: AgentHookCodexAppServer.launchProcess, now: { Date() })
    }

    init(
        executablePath: @escaping @Sendable () -> String?, codexHome: URL, launcher: @escaping AgentHookCodexAppServer.Launcher,
        now: @escaping @Sendable () -> Date
    ) {
        self.executablePath = executablePath
        self.codexHome = codexHome
        self.launcher = launcher
        self.now = now
    }

    /// The current weekly reading, or nil when Codex is not installed, not signed in, reports no weekly
    /// window, or names no account (a line is one account, so a reading without one cannot be shown). Concurrent callers share one fetch.
    public func reading() -> AgentUsageReading? {
        lock.lock()
        defer { lock.unlock() }
        let fetchTime = now()
        if let cached, fetchTime.timeIntervalSince(cached.fetchedAt) < Self.cacheSeconds { return cached.reading }
        let reading = fetch(at: fetchTime)
        cached = (fetchTime, reading)
        return reading
    }

    private func fetch(at fetchTime: Date) -> AgentUsageReading? {
        guard let executablePath = executablePath() else { return nil }
        // A Codex that cannot answer (too old for the method, signed out, wedged past the timeout) has no
        // reading to give. Reading usage is best-effort display, so the cause is not surfaced.
        guard
            let result = try? AgentHookCodexAppServer.withSession(
                executablePath: executablePath, codexHome: codexHome, timeoutSeconds: Self.readTimeoutSeconds, launcher: launcher,
                { (rateLimits: try $0.readRateLimits(), account: try $0.readAccount()) })
        else { return nil }
        return Self.reading(fromRateLimitsResult: result.rateLimits, accountResult: result.account, fetchedAt: fetchTime)
    }

    /// The weekly reading in an `account/rateLimits/read` result, labeled by the email in the matching
    /// `account/read` result. The weekly window is the one whose
    /// `windowDurationMins` is a week, whichever of `primary` and `secondary` carries it: which slot holds
    /// it depends on the plan (a plan with no short window reports the week as `primary`).
    static func reading(fromRateLimitsResult result: [String: Any], accountResult: [String: Any], fetchedAt: Date) -> AgentUsageReading? {
        guard let accountKey = result["accountId"] as? String, !accountKey.isEmpty,
            let email = (accountResult["account"] as? [String: Any])?["email"] as? String, !email.isEmpty,
            let snapshot = result["rateLimits"] as? [String: Any] else { return nil }
        let windows = ["primary", "secondary"].compactMap { snapshot[$0] as? [String: Any] }
        guard let weekly = windows.first(where: { ($0["windowDurationMins"] as? NSNumber)?.intValue == weeklyWindowMinutes }),
            let usedPercent = (weekly["usedPercent"] as? NSNumber)?.doubleValue, let resetsAt = (weekly["resetsAt"] as? NSNumber)?.doubleValue
        else { return nil }
        return AgentUsageReading(
            agent: .codex, percentLeft: AgentUsageReading.percentLeft(usedPercent: usedPercent), resetsAt: Date(timeIntervalSince1970: resetsAt),
            asOf: fetchedAt, accountKey: accountKey, accountEmail: email, planType: snapshot["planType"] as? String)
    }
}
