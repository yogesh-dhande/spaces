#if canImport(Darwin)
    import Foundation
    import Testing

    @testable import spacesterminalcore

    /// The Spaces statusline command in Claude Code's settings and the relay it runs: the user's own
    /// statusline must survive the install and keep producing exactly what the user saw before.
    @Suite struct AgentStatuslineTests {
        private let spacesPath = "/Applications/Spaces.app/Contents/MacOS/spaces"

        private func makeSettings(_ contents: String?) throws -> (url: URL, cleanup: () -> Void) {
            let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("statusline-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("settings.json")
            if let contents { try contents.write(to: url, atomically: true, encoding: .utf8) }
            return (url, { try? FileManager.default.removeItem(at: directory) })
        }

        private func statusLine(_ url: URL) throws -> [String: Any] {
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
            return root["statusLine"] as! [String: Any]
        }

        /// Claude's install as `CodingAgent.install` performs it: hooks and statusline in one write.
        private func install(_ url: URL, path: String? = nil) throws {
            let spaces = path ?? spacesPath
            try AgentHookJSONWriter.install(
                fileURL: url, bindings: CodingAgent.claudeCode.jsonEventBindings, spacesExecutablePath: spaces,
                editRoot: { try AgentHookClaudeStatusline.apply(to: &$0, path: url.path, spacesExecutablePath: spaces) })
        }

        // MARK: - Install

        @Test func installWithNoStatuslineChainsToNothing() throws {
            let (url, cleanup) = try makeSettings(nil)
            defer { cleanup() }

            try install(url)

            let command = try #require(try statusLine(url)["command"] as? String)
            #expect(AgentHookCommand.isSpacesOwned(command))
            #expect(AgentStatuslineRelay.chainedCommand(in: command) == nil)
            #expect(AgentHookCommand.embeddedExecutablePath(in: command) == spacesPath)
        }

        @Test func installCarriesTheUsersCommandAndKeepsTheirOtherSettings() throws {
            let (url, cleanup) = try makeSettings(
                #"{"model":"opus","statusLine":{"type":"command","command":"~/.claude/line.sh --fancy 'a b'","padding":2}}"#)
            defer { cleanup() }

            try install(url)

            let line = try statusLine(url)
            #expect(AgentStatuslineRelay.chainedCommand(in: try #require(line["command"] as? String)) == "~/.claude/line.sh --fancy 'a b'")
            #expect(line["padding"] as? Int == 2)
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
            #expect(root["model"] as? String == "opus")
        }

        @Test func reinstallIsByteIdenticalAndNeverChainsToItself() throws {
            let (url, cleanup) = try makeSettings(#"{"statusLine":{"type":"command","command":"line.sh"}}"#)
            defer { cleanup() }

            try install(url)
            let first = try Data(contentsOf: url)
            try install(url)
            try install(url)

            #expect(try Data(contentsOf: url) == first)
            #expect(AgentStatuslineRelay.chainedCommand(in: try #require(try statusLine(url)["command"] as? String)) == "line.sh")
        }

        @Test func reinstallForAnotherSpacesPathKeepsTheUsersCommand() throws {
            let (url, cleanup) = try makeSettings(#"{"statusLine":{"type":"command","command":"line.sh"}}"#)
            defer { cleanup() }
            try install(url, path: "/old/spaces")

            try install(url, path: "/new/spaces")

            let command = try #require(try statusLine(url)["command"] as? String)
            #expect(AgentHookCommand.embeddedExecutablePath(in: command) == "/new/spaces")
            #expect(AgentStatuslineRelay.chainedCommand(in: command) == "line.sh")
        }

        @Test func aStatuslineThatIsNotACommandIsRefusedAndLeftAlone() throws {
            let original = #"{"statusLine":{"type":"static","text":"hi"}}"#
            let (url, cleanup) = try makeSettings(original)
            defer { cleanup() }

            #expect(throws: AgentHookJSONWriter.UnsupportedConfigShapeError.self) { try install(url) }
            #expect(try String(contentsOf: url, encoding: .utf8) == original)
        }

        // MARK: - State

        @Test func installStateFollowsTheStatuslineEntry() throws {
            let (url, cleanup) = try makeSettings(#"{"statusLine":{"type":"command","command":"line.sh"}}"#)
            defer { cleanup() }
            func state(_ path: String?) -> AgentHookInstallState {
                AgentHookClaudeStatusline.installState(fileURL: url, spacesExecutablePath: path, fileManager: .default)
            }
            #expect(state(spacesPath) == .notInstalled)

            try install(url)
            #expect(state(spacesPath) == .current)
            #expect(state("/another/spaces") == .outdated)
            #expect(state(nil) == .outdated)
        }

        @Test func aClaudeInstallWithoutTheStatuslineReadsOutdated() throws {
            let (placeholder, cleanup) = try makeSettings(nil)
            defer { cleanup() }
            let home = placeholder.deletingLastPathComponent()
            let url = home.appendingPathComponent(".claude/settings.json")
            try AgentHookJSONWriter.install(
                fileURL: url, bindings: CodingAgent.claudeCode.jsonEventBindings, spacesExecutablePath: spacesPath, fileManager: .default)

            let before = CodingAgent.claudeCode.configState(
                home: home, fileManager: .default, agentExecutablePath: "/bin/claude", spacesExecutablePath: spacesPath)
            try install(url)
            let after = CodingAgent.claudeCode.configState(
                home: home, fileManager: .default, agentExecutablePath: "/bin/claude", spacesExecutablePath: spacesPath)

            #expect(before == .outdated)
            #expect(after == .current)
        }

        // MARK: - Command text

        @Test func chainSurvivesQuotesNewlinesAndSpaces() {
            let chained = "echo \"it's\"\n# trailing  comment"
            let command = AgentStatuslineRelay.command(spacesExecutablePath: "/path with 'quote/spaces", chainedCommand: chained)

            #expect(AgentStatuslineRelay.chainedCommand(in: command) == chained)
            #expect(AgentHookCommand.embeddedExecutablePath(in: command) == "/path with 'quote/spaces")
            #expect(AgentHookCommand.isSpacesOwned(command))
            #expect(AgentHookCommand.isCurrent(command))
        }

        // MARK: - Relay

        private func run(input: String = #"{"rate_limits":{}}"#, chain: String?, record: (Data) throws -> Void = { _ in }) throws -> (
            status: Int32, output: String
        ) {
            let pipe = Pipe()
            let status = try AgentStatuslineRelay.relay(
                input: Data(input.utf8), chainedCommand: chain, record: record, standardOutput: pipe.fileHandleForWriting)
            try pipe.fileHandleForWriting.close()
            return (status, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }

        @Test func relayFeedsTheChainedCommandTheSameInputAndPassesItsOutputThrough() throws {
            let input = #"{"session_id":"abc","model":{"display_name":"Opus"}}"#

            let result = try run(input: input, chain: #"printf '[%s]' "$(cat)""#)

            #expect(result.status == 0)
            #expect(result.output == "[\(input)]")
        }

        @Test func relayRecordsTheInputBeforeRunningTheChain() throws {
            var recorded: Data?

            let result = try run(input: "payload", chain: "echo shown", record: { recorded = $0 })

            #expect(recorded == Data("payload".utf8))
            #expect(result.output == "shown\n")
        }

        @Test func aFailingRecordingNeverReachesTheUsersOutput() throws {
            struct Boom: Error {}

            let result = try run(chain: "echo shown", record: { _ in throw Boom() })

            #expect(result.status == 0)
            #expect(result.output == "shown\n")
        }

        @Test func withNothingChainedTheRelayPrintsNothingAndSucceeds() throws {
            var recorded = false

            let result = try run(chain: nil, record: { _ in recorded = true })

            #expect(result.status == 0)
            #expect(result.output.isEmpty)
            #expect(recorded)
        }

        @Test func theChainedCommandsExitStatusIsKept() throws {
            let result = try run(chain: "echo partial; exit 3")

            #expect(result.status == 3)
            #expect(result.output == "partial\n")
        }

        @Test func aChainedCommandThatIgnoresItsInputStillRuns() throws {
            let big = String(repeating: "x", count: 1_000_000)

            let result = try run(input: big, chain: "echo ok")

            #expect(result.output == "ok\n")
        }
    }
#endif
