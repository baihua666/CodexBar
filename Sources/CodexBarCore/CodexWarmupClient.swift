import Foundation

public enum CodexWarmupError: Error, Sendable {
    case accountChanged
    case missingCLI
    case incompleteTurn
}

public protocol CodexWarmupServicing: Sendable {
    func readUsage() async throws -> UsageSnapshot
    func sendMinimalTurn() async throws
}

/// Uses Codex-owned credentials in place; never copies or refreshes token files itself.
public struct CodexWarmupClient: CodexWarmupServicing {
    public let homePath: String
    public let workspaceID: String
    @ProcessEnvironment private var baseEnvironment: [String: String]

    public init(
        homePath: String,
        workspaceID: String,
        environment: [String: String] = ProcessInfo.processInfo.environment)
    {
        self.homePath = homePath
        self.workspaceID = workspaceID
        self.baseEnvironment = environment
    }

    private func environment() throws -> [String: String] {
        var env = CodexHomeScope.scopedEnvironment(base: self.baseEnvironment, codexHome: self.homePath)
        // An ambient API key must not redirect an opted-in subscription request to API billing.
        for key in ["OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL"] {
            env.removeValue(forKey: key)
        }
        let credentials = try CodexOAuthCredentialsStore.load(env: env)
        guard !credentials.isAPIKey, credentials.source == .codexHome,
              ManagedCodexAccount.normalizeWorkspaceAccountID(credentials.accountId) ==
              ManagedCodexAccount.normalizeWorkspaceAccountID(self.workspaceID)
        else { throw CodexWarmupError.accountChanged }
        return env
    }

    public func readUsage() async throws -> UsageSnapshot {
        let env = try self.environment()
        // Background probes can tolerate a slower rate-limits response than interactive refreshes.
        let snapshot = try await UsageFetcher(
            environment: env,
            initializeTimeoutSeconds: 8,
            requestTimeoutSeconds: 8).loadLatestUsage()
        _ = try self.environment()
        return snapshot
    }

    public func sendMinimalTurn() async throws {
        var env = try self.environment()
        // Provider-specific by design: subscription activation requires a real turn through the Codex CLI.
        guard let resolution = defaultCodexExecutableResolver(env, "codex") else {
            throw CodexWarmupError.missingCLI
        }
        if let path = resolution.loginPATH { env["PATH"] = path.joined(separator: ":") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let instructions = directory.appendingPathComponent("instructions.txt")
        try "Reply with exactly OK. Do not use tools.".write(to: instructions, atomically: true, encoding: .utf8)
        let encoder = JSONEncoder()
        // JSON permits \/ but TOML does not. Keep filesystem separators literal for Codex's -c parser.
        encoder.outputFormatting = .withoutEscapingSlashes
        let quotedPath = try String(bytes: encoder.encode(instructions.path), encoding: .utf8) ?? "\"\""
        let arguments = Self.arguments(instructionsPathJSON: quotedPath)
        _ = try self.environment()
        let result = try await SubprocessRunner.run(
            binary: resolution.executable,
            arguments: arguments,
            environment: env,
            timeout: 90,
            maxOutputBytes: 1_048_576,
            currentDirectoryURL: directory,
            label: "codex-warmup")
        guard Self.hasCompletedTurn(result.stdout) else { throw CodexWarmupError.incompleteTurn }
        _ = try self.environment()
    }

    static func arguments(instructionsPathJSON: String) -> [String] {
        [
            "exec", "--ignore-user-config", "--ignore-rules", "--ephemeral", "--skip-git-repo-check",
            "--sandbox", "read-only", "--json", "-c", "approval_policy=\"never\"",
            "-c", "forced_login_method=\"chatgpt\"", "-c", "model_reasoning_effort=\"low\"",
            "-c", "features.shell_tool=false", "-c", "features.unified_exec=false",
            "-c", "features.apps=false", "-c", "web_search=\"disabled\"", "-c", "project_doc_max_bytes=0",
            "-c", "model_instructions_file=\(instructionsPathJSON)", "Reply with exactly OK. Do not use tools.",
        ]
    }

    static func hasCompletedTurn(_ output: String) -> Bool {
        let events = output.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        return events.contains { $0["type"] as? String == "turn.completed" } && events.contains {
            guard $0["type"] as? String == "item.completed",
                  let item = $0["item"] as? [String: Any] else { return false }
            return item["type"] as? String == "agent_message" && item["text"] is String
        }
    }
}

extension CodexWarmupServicing {
    /// Retry only the failed read. A verification retry must never replay the preceding turn.
    @MainActor
    package func readWarmupUsage(
        beforeRetry: (Int, String) async throws -> Void) async throws -> UsageSnapshot
    {
        let delays = [5, 20, 60]
        var retry = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await self.readUsage()
            } catch let error as RPCWireError {
                guard retry < delays.count else { throw error }
                let reason: String
                switch error {
                case .timeout: reason = "RPC timeout"
                case .malformed("codex app-server closed stdout"): reason = "RPC disconnected"
                case let .requestFailed(message) where message.hasPrefix("codex app-server stdin closed:"):
                    reason = "RPC disconnected"
                default: throw error
                }
                try await beforeRetry(delays[retry], reason)
                retry += 1
            }
        }
    }
}
