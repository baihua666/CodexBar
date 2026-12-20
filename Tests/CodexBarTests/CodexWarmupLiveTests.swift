import CodexBarCore
import Foundation
import Testing

/// Explicit developer-only live probe. The ordinary suite never reads credentials or sends a turn.
struct CodexWarmupLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CODEXBAR_WARMUP_LIVE"] == "1"))
    func `read real quota and optionally validate one minimal turn`() async throws {
        let env = ProcessInfo.processInfo.environment
        let home = CodexHomeScope.ambientHomeURL(env: env).path
        let scope = CodexCredentialFileAccess.FixtureScope(files: [CodexAuthFingerprint.authFileURL(homePath: home)])
        try await CodexCredentialFileAccess.withFixtureScope(scope) {
            try await self.probe(home: home, env: env)
        }
    }

    private func probe(home: String, env: [String: String]) async throws {
        let credentials = try CodexOAuthCredentialsStore.load(env: env)
        let workspace = try #require(credentials.accountId)
        let client = CodexWarmupClient(homePath: home, workspaceID: workspace, environment: env)
        let before = try await client.readUsage()
        Self.report("before", before)
        #expect(before.primary != nil || before.secondary != nil)
        guard env["CODEXBAR_WARMUP_LIVE_SEND"] == "1" else { return }
        try await client.sendMinimalTurn()
        try await Task.sleep(for: .seconds(3))
        let after = try await client.readUsage()
        Self.report("after", after)
        print("warmup_live message_completed=true countdown_advanced=" +
            String(CodexWarmupState.countdownAdvanced(before: before, after: after, now: Date())))
    }

    private static func report(_ phase: String, _ snapshot: UsageSnapshot) {
        for (name, window) in [("session", snapshot.primary), ("weekly", snapshot.secondary)] {
            guard let window else { continue }
            print("warmup_live \(phase) \(name) used_percent=\(window.usedPercent) " +
                "resets_at=\(window.resetsAt?.ISO8601Format() ?? "unavailable")")
        }
    }
}
