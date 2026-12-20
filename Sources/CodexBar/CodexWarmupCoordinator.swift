import AppKit
import CodexBarCore
import IOKit.pwr_mgt
import Observation

struct CodexWarmupEvent: Codable, Equatable {
    var date = Date()
    var status = ""
}

struct CodexWarmupRecord: Codable {
    var enabled = false
    var state = CodexWarmupState()
    var lastCheck: Date?
    var status = "Not checked"
    var history: [CodexWarmupEvent] = []

    /// Synthesized decoding ignores default values for keys missing in older payloads.
    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.state = try container.decodeIfPresent(CodexWarmupState.self, forKey: .state) ?? CodexWarmupState()
        self.lastCheck = try container.decodeIfPresent(Date.self, forKey: .lastCheck)
        self.status = try container.decodeIfPresent(String.self, forKey: .status) ?? "Not checked"
        self.history = try container.decodeIfPresent([CodexWarmupEvent].self, forKey: .history) ?? []
    }
}

@MainActor
@Observable
final class CodexWarmupCoordinator {
    private(set) var records: [String: CodexWarmupRecord] = [:]
    private(set) var isRunning = false
    private(set) var storageError: String?
    @ObservationIgnored private let accounts: () -> [CodexVisibleAccount]
    @ObservationIgnored private let homePath: (CodexVisibleAccount) -> String?
    @ObservationIgnored private let clientFactory: (String, String) -> any CodexWarmupServicing
    @ObservationIgnored private let retrySleep: (Int) async throws -> Void
    @ObservationIgnored private let pause: () async throws -> Void
    @ObservationIgnored private let notificationsEnabled: () -> Bool
    @ObservationIgnored private let zeroReminder: (@MainActor (String, Date?) -> Void)?
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private let logger = CodexBarLog.logger("codex-warmup")

    convenience init(settings: SettingsStore) {
        self.init(
            accounts: { [weak settings] in settings?.codexVisibleAccountProjection.visibleAccounts ?? [] },
            homePath: { [weak settings] account in
                switch account.selectionSource {
                case .liveSystem: CodexHomeScope.ambientHomeURL(env: ProcessInfo.processInfo.environment).path
                case let .profileHome(path): path
                case .managedAccount: settings?.managedCodexRemoteHomePath(forActiveSource: account.selectionSource)
                }
            },
            notificationsEnabled: { [weak settings] in settings?.sessionQuotaNotificationsEnabled ?? false },
            zeroReminder: Self.defaultZeroReminder)
    }

    init(
        accounts: @escaping () -> [CodexVisibleAccount],
        homePath: @escaping (CodexVisibleAccount) -> String?,
        fileURL: URL? = nil,
        clientFactory: @escaping (String, String) -> any CodexWarmupServicing = {
            CodexWarmupClient(homePath: $0, workspaceID: $1)
        },
        retrySleep: @escaping (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        pause: @escaping () async throws -> Void = { try await Task.sleep(for: .seconds(3)) },
        notificationsEnabled: @escaping () -> Bool = { false },
        zeroReminder: (@MainActor (String, Date?) -> Void)? = nil)
    {
        self.accounts = accounts
        self.homePath = homePath
        self.clientFactory = clientFactory
        self.retrySleep = retrySleep
        self.pause = pause
        self.notificationsEnabled = notificationsEnabled
        self.zeroReminder = zeroReminder
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexBar/codex-warmup.json")
        do {
            if FileManager.default.fileExists(atPath: self.fileURL.path) {
                self.records = try JSONDecoder().decode(
                    [String: CodexWarmupRecord].self, from: Data(contentsOf: self.fileURL))
            }
        } catch {
            self.storageError = "Cannot read warmup state. Automatic messages are paused."
        }
    }

    func start() {
        guard self.timer == nil, !TestProcessSafety.isRunning else { return }
        self.timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
        self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main)
        { [weak self] _ in
            Task { @MainActor in
                // Wake networking can lag behind the workspace notification.
                try? await Task.sleep(for: .seconds(10))
                await self?.check(force: true)
            }
        }
        Task { await self.check() }
    }

    func setEnabled(_ enabled: Bool, account: CodexVisibleAccount) {
        guard self.storageError == nil, account.workspaceAccountID != nil else { return }
        let key = Self.key(account)
        var record = self.records[key] ?? CodexWarmupRecord()
        record.enabled = enabled
        self.records[key] = record
        _ = self.persist()
    }

    func record(for account: CodexVisibleAccount) -> CodexWarmupRecord? {
        self.records[Self.key(account)]
    }

    private static func key(_ account: CodexVisibleAccount) -> String {
        // The same remote workspace can appear through multiple homes. Consent and deduplication
        // follow the remote identity, not a mutable label or the currently selected profile.
        ManagedCodexAccount.normalizeWorkspaceAccountID(account.workspaceAccountID) ?? account.id
    }

    func check(force: Bool = false, sendMessages: Bool = true) async {
        guard !self.isRunning, self.storageError == nil else { return }
        guard self.records.values.contains(where: \.enabled) else { return }
        self.isRunning = true
        defer { self.isRunning = false }
        var assertion = IOPMAssertionID(0)
        let asserted = !TestProcessSafety.isRunning && IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "CodexBar hourly quota check" as CFString,
            &assertion) == kIOReturnSuccess
        defer { if asserted { IOPMAssertionRelease(assertion) } }
        var seen: Set<String> = []
        var skipped: [String: String] = [:]
        for account in self.accounts() {
            let key = Self.key(account)
            guard seen.insert(key).inserted,
                  let record = self.record(for: account), record.enabled,
                  force || Date().timeIntervalSince(record.lastCheck ?? .distantPast) >= 3600
            else { continue }
            // Persist why an enabled account was not checked; a silent skip reads as "warmup stopped".
            guard let workspace = account.workspaceAccountID else {
                skipped[key] = "Skipped: account has no remote workspace ID"
                continue
            }
            guard let home = self.homePath(account) else {
                skipped[key] = "Skipped: no Codex home for account"
                continue
            }
            await self.checkAccount(account, home: home, workspace: workspace, sendMessages: sendMessages)
        }
        for (key, record) in self.records where record.enabled && !seen.contains(key) {
            skipped[key] = "Skipped: account is not in the visible account list"
        }
        var skipChanged = false
        for (key, reason) in skipped where self.records[key]?.status != reason {
            self.records[key]?.status = reason
            skipChanged = true
        }
        if skipChanged { _ = self.persist() }
    }

    /// Manual trigger: sends even when this window was already attempted, bypassing the per-window
    /// dedup and the one-hour cooldown. Safety gates (enabled account, confirmed-zero window,
    /// credential match) still apply.
    func warmUpNow(_ account: CodexVisibleAccount) async {
        guard !self.isRunning, self.storageError == nil, self.record(for: account)?.enabled == true,
              let workspace = account.workspaceAccountID, let home = self.homePath(account)
        else { return }
        self.isRunning = true
        defer { self.isRunning = false }
        await self.checkAccount(
            account, home: home, workspace: workspace, sendMessages: true, bypassingDedup: true)
    }

    private func checkAccount(
        _ account: CodexVisibleAccount,
        home: String,
        workspace: String,
        sendMessages: Bool,
        bypassingDedup: Bool = false) async
    {
        let client = self.clientFactory(home, workspace)
        let key = Self.key(account)
        func read(_ phase: String) async throws -> UsageSnapshot {
            try await client.readWarmupUsage { seconds, reason in
                guard self.isStillEnabled(account) else { throw CancellationError() }
                let status = "\(phase): \(reason); retrying read in \(seconds)s"
                self.records[key]?.status = status
                self.logger.warning("\(status)")
                try await self.retrySleep(seconds)
                guard self.isStillEnabled(account), self.homePath(account) == home else { throw CancellationError() }
            }
        }
        var sent = false
        do {
            let before = try await read("Checking quota")
            self.records[key]?.state.observe(before)
            self.recordCheck(key, snapshot: before, status: "Checked")
            guard self.persist(), sendMessages, self.isStillEnabled(account) else { return }
            var state = self.records[key]?.state ?? CodexWarmupState()
            let candidates = state.candidates(in: before, now: Date(), bypassingDedup: bypassingDedup)
            guard !candidates.isEmpty else { return }
            // Confirm fresh zeros; never activate from a stale display cache or a single anomalous response.
            try await self.pause()
            let confirmed = try await read("Confirming zero usage")
            let confirmedCandidates = state.candidates(
                in: confirmed, now: Date(), bypassingDedup: bypassingDedup)
            // Inactive accounts can project resetsAt as "last probe + window", so the anchor drifts
            // between the two confirmation reads. Match windows by index, not by exact reset instant.
            let beforeIndices = Set(candidates.map(Self.windowIndex(of:)))
            let keys = Set(confirmedCandidates.filter { beforeIndices.contains(Self.windowIndex(of: $0)) })
            guard !keys.isEmpty, self.isStillEnabled(account) else { return }
            try Task.checkCancellation()
            self.postZeroReminder(account: account, keys: keys, in: confirmed)
            state.recordAttempt(keys, at: Date())
            self.records[key]?.state = state
            self.records[key]?.status = "Sending; an uncertain result will not be retried in this window"
            guard self.persist() else { return }
            try await client.sendMinimalTurn()
            sent = true
            try await self.pause()
            let after = try await read("Verifying sent message")
            state.recordVerification(after)
            self.records[key]?.state = state
            let status = CodexWarmupState.countdownAdvanced(before: confirmed, after: after, now: Date())
                ? "Message sent; countdown advanced" : "Message sent; countdown change not confirmed"
            self.appendHistory(key, status: status)
            self.recordCheck(key, snapshot: after, status: status)
        } catch {
            self.records[key]?.lastCheck = Date()
            // Provider/CLI errors can contain private response data. Never persist their raw
            // descriptions; the diagnostic name carries only the type or enum case.
            let outcome = sent ? "Message sent; verification failed" : "Check or activation failed"
            let message = "\(outcome) (\(Self.diagnosticName(for: error))); " +
                "check login, workspace, network and CLI version"
            self.records[key]?.status = message
            self.appendHistory(key, status: message)
            self.logger.warning("Warmup check failed: \(type(of: error)); no automatic same-window resend")
        }
        _ = self.persist()
    }

    /// One reminder per confirmed zero window, posted before the send: activation at an unofficial
    /// reset bills paid balance instead of quota, and the user may prefer to wait for the reset.
    private func postZeroReminder(
        account: CodexVisibleAccount,
        keys: Set<String>,
        in snapshot: UsageSnapshot)
    {
        guard self.notificationsEnabled(), let zeroReminder = self.zeroReminder else { return }
        zeroReminder(account.displayName, Self.nearestResetAt(of: keys, in: snapshot))
    }

    /// Earliest official reset among the confirmed zero windows; nil when the provider publishes none.
    private static func nearestResetAt(of keys: Set<String>, in snapshot: UsageSnapshot) -> Date? {
        [snapshot.primary, snapshot.secondary].enumerated().compactMap { index, window in
            guard let window, let resetsAt = window.resetsAt,
                  keys.contains("\(index):\(String(Int(resetsAt.timeIntervalSince1970)))")
            else { return nil }
            return resetsAt
        }.min()
    }

    private static let defaultZeroReminder: @MainActor (String, Date?) -> Void = { displayName, resetAt in
        let body = if let resetAt {
            String(
                format: L("warmup_zero_reminder_body"),
                displayName,
                resetAt.formatted(date: .abbreviated, time: .shortened))
        } else {
            String(format: L("warmup_zero_reminder_body_no_reset"), displayName)
        }
        AppNotifications.shared.post(
            idPrefix: "codex-warmup-zero",
            title: L("warmup_zero_reminder_title"),
            body: body)
        (NSSound(named: "Glass") ?? NSSound(named: "Ping"))?.play()
    }

    /// Only enum case names and type names are persisted; raw error descriptions can embed private
    /// provider response bodies.
    private static func diagnosticName(for error: Error) -> String {
        switch error {
        case let error as UsageError:
            String(describing: error)
        case let error as CodexWarmupError:
            String(describing: error)
        default:
            String(describing: type(of: error))
        }
    }

    private func appendHistory(_ key: String, status: String) {
        self.records[key]?.history.append(CodexWarmupEvent(date: Date(), status: status))
        if let count = self.records[key]?.history.count, count > 20 {
            self.records[key]?.history.removeFirst(count - 20)
        }
    }

    private static func windowIndex(of key: String) -> String {
        key.split(separator: ":", maxSplits: 1).first.map(String.init) ?? key
    }

    private func isStillEnabled(_ account: CodexVisibleAccount) -> Bool {
        self.record(for: account)?.enabled == true && self.accounts().contains {
            $0.id == account.id && $0.workspaceAccountID == account.workspaceAccountID &&
                $0.selectionSource == account.selectionSource
        }
    }

    private func recordCheck(_ id: String, snapshot: UsageSnapshot, status: String) {
        let session = Self.describe(snapshot.primary)
        let weekly = Self.describe(snapshot.secondary)
        self.records[id]?.lastCheck = Date()
        self.records[id]?.status = "\(status) · Session \(session) · Weekly \(weekly)"
        self.logger.info("\(status); session=\(session); weekly=\(weekly)")
    }

    private static func describe(_ window: RateWindow?) -> String {
        guard let window else { return "unavailable" }
        return "\(window.usedPercent)% used, reset \(window.resetsAt?.ISO8601Format() ?? "unavailable")"
    }

    @discardableResult
    private func persist() -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(self.records).write(to: self.fileURL, options: .atomic)
            return true
        } catch {
            self.storageError = "Cannot save warmup state. Automatic messages are paused."
            return false
        }
    }
}
