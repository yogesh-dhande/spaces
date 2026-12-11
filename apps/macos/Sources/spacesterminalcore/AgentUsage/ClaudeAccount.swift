import Foundation

/// The Claude account a Claude Code install is signed in to, as Claude Code's own config names it.
///
/// The statusline relay runs as a child of Claude Code, so it inherits `CLAUDE_CONFIG_DIR` and reads the
/// same config file Claude Code does. That file also holds unrelated state and can reach megabytes, so
/// only `oauthAccount` is picked out of it and nothing else is kept or logged.
public struct ClaudeAccount: Sendable, Equatable {
    public let key: String
    public let email: String
    /// Claude's plan display name, for example "Ultra".
    public let plan: String?

    public init(key: String, email: String, plan: String?) {
        self.key = key
        self.email = email
        self.plan = plan
    }

    /// The account in `$CLAUDE_CONFIG_DIR/.claude.json`, or `~/.claude.json` when the variable is unset.
    /// Nil when the file, its `oauthAccount`, or that account's uuid or email is missing: a reading
    /// without an account cannot be shown, so nothing is recorded for the run.
    public static func load(
        environment: [String: String] = ProcessInfo.processInfo.environment, home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) -> ClaudeAccount? {
        let file: URL
        if let directory = environment["CLAUDE_CONFIG_DIR"], !directory.isEmpty {
            file = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(".claude.json")
        } else {
            file = home.appendingPathComponent(".claude.json")
        }
        struct Config: Decodable {
            struct OAuthAccount: Decodable {
                let accountUuid: String?
                let emailAddress: String?
                let planDisplayName: String?
            }
            let oauthAccount: OAuthAccount?
        }
        guard let data = try? Data(contentsOf: file), let account = (try? JSONDecoder().decode(Config.self, from: data))?.oauthAccount,
            let key = account.accountUuid, !key.isEmpty, let email = account.emailAddress, !email.isEmpty
        else { return nil }
        return ClaudeAccount(key: key, email: email, plan: account.planDisplayName.flatMap { $0.isEmpty ? nil : $0 })
    }
}
