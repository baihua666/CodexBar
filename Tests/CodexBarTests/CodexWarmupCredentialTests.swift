import Foundation
import Testing
@testable import CodexBarCore

struct CodexWarmupCredentialTests {
    @Test
    func `a selected workspace cannot send through another auth file workspace`() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let auth = home.appendingPathComponent("auth.json")
        try Data("""
        {"tokens":{"access_token":"synthetic","refresh_token":"synthetic","account_id":"workspace-a"}}
        """.utf8).write(to: auth)
        let client = CodexWarmupClient(homePath: home.path, workspaceID: "workspace-b", environment: [:])
        try await CodexCredentialFileAccess.withFixtureScope(.init(files: [auth])) {
            do {
                _ = try await client.readUsage()
                Issue.record("A mismatched workspace must be rejected before launching Codex")
            } catch CodexWarmupError.accountChanged {
                // Expected: no process and no provider request.
            }
        }
    }

    @Test
    func `missing scoped credentials never fall back to the system account`() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let client = CodexWarmupClient(homePath: home.path, workspaceID: "workspace-a", environment: [:])
        await #expect(throws: (any Error).self) { try await client.readUsage() }
    }
}
