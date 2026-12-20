import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCore

private actor WarmupTestClient: CodexWarmupServicing {
    var timeoutReads: Set<Int> = []
    var reads = 0
    var sends = 0
    let failSend: Bool
    /// Models an inactive account whose provider projects resetsAt as last-probe + window.
    let floatingAnchor: Bool
    let stateURL: URL
    var readError: (any Error)?

    init(stateURL: URL, failSend: Bool = false, floatingAnchor: Bool = false) {
        self.stateURL = stateURL
        self.failSend = failSend
        self.floatingAnchor = floatingAnchor
    }

    func timeOut(on reads: Set<Int>) {
        self.timeoutReads = reads
    }

    func setReadError(_ error: (any Error)?) {
        self.readError = error
    }

    func readUsage() async throws -> UsageSnapshot {
        self.reads += 1
        if self.timeoutReads.contains(self.reads) { throw RPCWireError.timeout(method: "account/rateLimits/read") }
        if let readError { throw readError }
        let resetsAt: Date? = self.floatingAnchor
            ? Date().addingTimeInterval(7 * 24 * 60 * 60)
            : (self.sends > 0 ? Date(timeIntervalSince1970: 4_000_000_000) : nil)
        return UsageSnapshot(
            primary: RateWindow(
                usedPercent: 0,
                windowMinutes: 300,
                resetsAt: resetsAt,
                resetDescription: nil),
            secondary: RateWindow(usedPercent: 30, windowMinutes: 10080, resetsAt: nil, resetDescription: nil),
            updatedAt: Date())
    }

    func sendMinimalTurn() async throws {
        let saved = try JSONDecoder().decode([String: CodexWarmupRecord].self, from: Data(contentsOf: self.stateURL))
        #expect(saved.values.contains { $0.state.awaitingVerification && $0.state.lastAttemptAt != nil })
        self.sends += 1
        if self.failSend { throw CodexWarmupError.incompleteTurn }
    }
}

@MainActor
struct CodexWarmupCoordinatorTests {
    @Test
    func `read only check never sends and activation persists intent before sending`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        let coordinator = self.coordinator(account, url: url, client: client)
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true, sendMessages: false)
        #expect(await client.reads == 1)
        #expect(await client.sends == 0)
        await coordinator.check(force: true)
        #expect(await client.sends == 1)
        #expect(coordinator.records[account.id]?.status.contains("countdown advanced") == true)
        await coordinator.check(force: true)
        #expect(await client.sends == 1)
    }

    @Test
    func `RPC retries stay in the failed phase and never replay a sent message`() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let client = WarmupTestClient(stateURL: url)
        await client.timeOut(on: [1, 3, 5, 6, 7])
        let account = Self.account("account-one")
        var delays: [Int] = []
        let coordinator = CodexWarmupCoordinator(
            accounts: { [account] },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            retrySleep: { delays.append($0) },
            pause: {})
        coordinator.setEnabled(true, account: account)
        await coordinator.check()
        #expect(delays == [5, 5, 5, 20, 60])
        #expect(await client.reads == 8)
        #expect(await client.sends == 1)
        #expect(coordinator.record(for: account)?.state.awaitingVerification == false)
        #expect(coordinator.record(for: account)?.status.contains("countdown advanced") == true)
    }

    @Test
    func `manual and scheduled work cannot overlap a retry and removing the account stops it`() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let client = WarmupTestClient(stateURL: url)
        await client.timeOut(on: [2])
        let account = Self.account("account-one")
        var accounts = [account]
        weak var active: CodexWarmupCoordinator?
        let coordinator = CodexWarmupCoordinator(
            accounts: { accounts },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            retrySleep: { _ in
                await active?.check(force: true)
                await active?.warmUpNow(account)
                accounts = []
            },
            pause: {})
        active = coordinator
        coordinator.setEnabled(true, account: account)
        await coordinator.warmUpNow(account)
        #expect(await client.reads == 2)
        #expect(await client.sends == 0)
        #expect(!coordinator.isRunning)
    }

    @Test
    func `exhausted verification retries survive restart without resending`() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let client = WarmupTestClient(stateURL: url)
        await client.timeOut(on: [3, 4, 5, 6])
        let account = Self.account("account-one")
        let coordinator = self.coordinator(account, url: url, client: client)
        coordinator.setEnabled(true, account: account)
        await coordinator.check()
        #expect(await client.reads == 6)
        #expect(coordinator.record(for: account)?.state.awaitingVerification == true)
        #expect(coordinator.record(for: account)?.status.contains("Message sent; verification failed") == true)
        let restored = self.coordinator(account, url: url, client: client)
        await restored.check(force: true)
        #expect(await client.sends == 1)
        #expect(restored.record(for: account)?.state.awaitingVerification == false)
    }

    @Test
    func `read only recovery stays read only and provider rejections do not retry`() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        let coordinator = self.coordinator(account, url: url, client: client)
        coordinator.setEnabled(true, account: account)
        await client.timeOut(on: [1])
        await coordinator.check(sendMessages: false)
        #expect(await client.reads == 2)
        await client.setReadError(RPCWireError.requestFailed("private response"))
        await coordinator.check(force: true)
        #expect(await client.reads == 3)
        #expect(await client.sends == 0)
        #expect(coordinator.record(for: account)?.status.contains("private response") == false)
    }

    @Test
    func `failed send survives restart without another message`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url, failSend: true)
        let account = Self.account("account-one")
        let coordinator = self.coordinator(account, url: url, client: client)
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true)
        let restored = self.coordinator(account, url: url, client: client)
        await restored.check(force: true)
        #expect(await client.sends == 1)
    }

    @Test
    func `account removal or disabling during confirmation prevents send`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        var accounts = [account]
        let coordinator = CodexWarmupCoordinator(
            accounts: { accounts },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            pause: { accounts = [] })
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true)
        #expect(await client.sends == 0)
    }

    @Test
    func `floating reset anchor between confirmation reads still sends`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url, floatingAnchor: true)
        let account = Self.account("account-one")
        // The production verifier requires the anchor to move by more than one second between the
        // confirmation read and the post-send read, so keep a real (small) pause instead of none.
        let coordinator = CodexWarmupCoordinator(
            accounts: { [account] },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            pause: { try? await Task.sleep(for: .milliseconds(1500)) })
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true)
        #expect(await client.sends == 1)
        #expect(coordinator.records[account.id]?.status.contains("countdown advanced") == true)
    }

    @Test
    func `manual warmup bypasses per-window dedup and cooldown`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        let coordinator = self.coordinator(account, url: url, client: client)
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true)
        #expect(await client.sends == 1)
        await coordinator.warmUpNow(account)
        #expect(await client.sends == 2)
    }

    @Test
    func `failed check persists error diagnostic name without raw provider data`() async {
        struct OpaqueProbeError: Error {}

        let cases: [(error: any Error, name: String)] = [
            (UsageError.noRateLimitsFound, "noRateLimitsFound"),
            (CodexWarmupError.accountChanged, "accountChanged"),
            (OpaqueProbeError(), "OpaqueProbeError"),
        ]
        for testCase in cases {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("state.json")
            let client = WarmupTestClient(stateURL: url)
            await client.setReadError(testCase.error)
            let account = Self.account("account-one")
            let coordinator = self.coordinator(account, url: url, client: client)
            coordinator.setEnabled(true, account: account)
            await coordinator.check(force: true)
            let status = coordinator.records[account.id]?.status
            #expect(status?.contains("Check or activation failed (\(testCase.name))") == true)
        }
    }

    @Test
    func `enabled account without workspace id records skip reason`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let invisibleAccount = CodexVisibleAccount(
            id: "account-one",
            email: "synthetic@example.com",
            workspaceAccountID: nil,
            storedAccountID: nil,
            selectionSource: .liveSystem,
            isActive: true,
            isLive: true,
            canReauthenticate: false,
            canRemove: false)
        let coordinator = CodexWarmupCoordinator(
            accounts: { [invisibleAccount] },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            pause: {})
        coordinator.setEnabled(true, account: Self.account("account-one"))
        await coordinator.check(force: true)
        #expect(coordinator.records["account-one"]?.status == "Skipped: account has no remote workspace ID")
        #expect(await client.reads == 0)
    }

    @Test
    func `enabled account without home records skip reason`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        let coordinator = CodexWarmupCoordinator(
            accounts: { [account] },
            homePath: { _ in nil },
            fileURL: url,
            clientFactory: { _, _ in client },
            pause: {})
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true)
        #expect(coordinator.records[account.id]?.status == "Skipped: no Codex home for account")
        #expect(await client.reads == 0)
    }

    @Test
    func `enabled record for account missing from visible list records skip reason`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        let coordinator = CodexWarmupCoordinator(
            accounts: { [] },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            pause: {})
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true)
        #expect(coordinator.records[account.id]?.status == "Skipped: account is not in the visible account list")
        #expect(await client.reads == 0)
    }

    @Test
    func `manual warmup is ignored when account is disabled`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        let coordinator = self.coordinator(account, url: url, client: client)
        await coordinator.warmUpNow(account)
        #expect(await client.sends == 0)
    }

    @Test
    func `send outcomes append to history capped at twenty entries`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        let coordinator = self.coordinator(account, url: url, client: client)
        coordinator.setEnabled(true, account: account)
        await coordinator.warmUpNow(account)
        #expect(coordinator.records[account.id]?.history.count == 1)
        #expect(coordinator.records[account.id]?.history.first?.status.contains("Message sent") == true)
        for _ in 0..<25 {
            await coordinator.warmUpNow(account)
        }
        #expect(coordinator.records[account.id]?.history.count == 20)
    }

    @Test
    func `record written before history existed still decodes`() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let legacy = """
        {"account-one":{
            "enabled":true,
            "state":{"attemptedWindows":["0:1"],"lastUsed":[0,30],"awaitingVerification":false},
            "lastCheck":812171882.911379,
            "status":"Message sent; countdown advanced"
        }}
        """
        try Data(legacy.utf8).write(to: url)
        let coordinator = self.coordinator(
            Self.account("account-one"),
            url: url,
            client: WarmupTestClient(stateURL: url))
        #expect(coordinator.storageError == nil)
        let record = coordinator.records["account-one"]
        #expect(record?.enabled == true)
        #expect(record?.history == [])
        #expect(record?.state.attemptedWindows == ["0:1"])
    }

    @Test
    func `invalid persisted state fails closed without affecting ordinary usage`() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("broken".utf8).write(to: url)
        let coordinator = self.coordinator(
            Self.account("account-one"),
            url: url,
            client: WarmupTestClient(stateURL: url))
        #expect(coordinator.storageError != nil)
        #expect(coordinator.records.isEmpty)
    }

    @Test
    func `account settings remain isolated`() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let first = Self.account("account-one")
        let second = Self.account("account-two")
        let coordinator = self.coordinator(first, url: url, client: WarmupTestClient(stateURL: url))
        coordinator.setEnabled(true, account: first)
        coordinator.setEnabled(false, account: second)
        #expect(coordinator.records[first.id]?.enabled == true)
        #expect(coordinator.records[second.id]?.enabled == false)
    }

    @Test
    func `zero balance reminder fires once per confirmed window`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        var reminders: [(String, Date?)] = []
        let coordinator = CodexWarmupCoordinator(
            accounts: { [account] },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            pause: {},
            notificationsEnabled: { true },
            zeroReminder: { name, resetAt in reminders.append((name, resetAt)) })
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true)
        #expect(await client.sends == 1)
        #expect(reminders.count == 1)
        // The test client publishes no reset time until after the send.
        #expect(reminders.first?.1 == nil)
        // The attempted window is deduped, so a re-check neither resends nor re-reminds.
        await coordinator.check(force: true)
        #expect(await client.sends == 1)
        #expect(reminders.count == 1)
    }

    @Test
    func `zero balance reminder carries earliest confirmed reset time`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url, floatingAnchor: true)
        let account = Self.account("account-one")
        var reminders: [(String, Date?)] = []
        // The production verifier requires the anchor to move between reads; keep a real pause.
        let coordinator = CodexWarmupCoordinator(
            accounts: { [account] },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            pause: { try? await Task.sleep(for: .milliseconds(1500)) },
            notificationsEnabled: { true },
            zeroReminder: { name, resetAt in reminders.append((name, resetAt)) })
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true)
        #expect(await client.sends == 1)
        #expect(reminders.count == 1)
        #expect(reminders.first?.1 != nil)
    }

    @Test
    func `zero balance reminder respects notification setting`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        var reminders: [(String, Date?)] = []
        let coordinator = CodexWarmupCoordinator(
            accounts: { [account] },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            pause: {},
            notificationsEnabled: { false },
            zeroReminder: { name, resetAt in reminders.append((name, resetAt)) })
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true)
        #expect(await client.sends == 1)
        #expect(reminders.isEmpty)
    }

    @Test
    func `read only check does not send zero balance reminder`() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("state.json")
        let client = WarmupTestClient(stateURL: url)
        let account = Self.account("account-one")
        var reminders: [(String, Date?)] = []
        let coordinator = CodexWarmupCoordinator(
            accounts: { [account] },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            pause: {},
            notificationsEnabled: { true },
            zeroReminder: { name, resetAt in reminders.append((name, resetAt)) })
        coordinator.setEnabled(true, account: account)
        await coordinator.check(force: true, sendMessages: false)
        #expect(await client.sends == 0)
        #expect(reminders.isEmpty)
        await coordinator.check(force: true)
        #expect(await client.sends == 1)
        #expect(reminders.count == 1)
    }

    private func coordinator(
        _ account: CodexVisibleAccount,
        url: URL,
        client: WarmupTestClient) -> CodexWarmupCoordinator
    {
        CodexWarmupCoordinator(
            accounts: { [account] },
            homePath: { _ in "/synthetic" },
            fileURL: url,
            clientFactory: { _, _ in client },
            retrySleep: { _ in },
            pause: {})
    }

    private static func account(_ id: String) -> CodexVisibleAccount {
        CodexVisibleAccount(
            id: id,
            email: "synthetic@example.com",
            workspaceAccountID: id,
            storedAccountID: nil,
            selectionSource: .liveSystem,
            isActive: true,
            isLive: true,
            canReauthenticate: false,
            canRemove: false)
    }
}
