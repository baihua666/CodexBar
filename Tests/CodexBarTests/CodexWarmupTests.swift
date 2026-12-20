import CodexBarWakeSupport
import Foundation
import Testing
@testable import CodexBarCore

struct CodexWarmupTests {
    private let now = Date(timeIntervalSince1970: 100_000)

    @Test
    func `unused windows can activate without predicting their reset time`() {
        let snapshot = self.snapshot(session: 0, weekly: 30, reset: nil)
        #expect(CodexWarmupState().candidates(in: snapshot, now: self.now) == ["0:inactive"])
    }

    @Test
    func `reset to zero is detected even when the reset timestamp stays unchanged`() {
        var state = CodexWarmupState()
        let zero = self.snapshot(session: 0, weekly: 30)
        state.recordVerification(zero)
        state.observe(self.snapshot(session: 45, weekly: 30))
        state.observe(zero)
        #expect(!state.candidates(in: zero, now: self.now).isEmpty)
    }

    @Test
    func `unknown send adopts its next observed window instead of resending`() {
        var state = CodexWarmupState()
        let before = self.snapshot(session: 0, weekly: 30, reset: nil)
        state.recordAttempt(state.candidates(in: before, now: self.now), at: self.now)
        let after = self.snapshot(session: 0, weekly: 30, reset: self.now.addingTimeInterval(18000))
        state.observe(after)
        #expect(state.candidates(in: after, now: self.now.addingTimeInterval(7200)).isEmpty)
    }

    @Test
    func `weekly only accounts retain their lane identity and can activate`() {
        let snapshot = UsageSnapshot(
            primary: nil,
            secondary: RateWindow(usedPercent: 0, windowMinutes: 10080, resetsAt: nil, resetDescription: nil),
            updatedAt: self.now)
        var state = CodexWarmupState()
        #expect(state.candidates(in: snapshot, now: self.now) == ["1:inactive"])
        state.recordVerification(snapshot)
        #expect(state.candidates(in: snapshot, now: self.now).isEmpty)
        #expect(CodexWarmupState().candidates(
            in: UsageSnapshot(primary: nil, secondary: nil, updatedAt: self.now), now: self.now).isEmpty)
    }

    @Test
    func `active and exhausted windows never send`() {
        for snapshot in [
            self.snapshot(session: 5, weekly: 30),
            self.snapshot(session: 0, weekly: 100),
            self.snapshot(session: 100, weekly: 0),
            self.snapshot(session: .nan, weekly: 0),
        ] {
            #expect(CodexWarmupState().candidates(in: snapshot, now: self.now).isEmpty)
        }
    }

    @Test
    func `same window is not retried after an uncertain send or restart`() throws {
        let snapshot = self.snapshot(session: 0, weekly: 30)
        var state = CodexWarmupState()
        state.recordAttempt(state.candidates(in: snapshot, now: self.now), at: self.now)
        let restored = try JSONDecoder().decode(CodexWarmupState.self, from: JSONEncoder().encode(state))
        #expect(restored.candidates(in: snapshot, now: self.now.addingTimeInterval(7200)).isEmpty)
    }

    @Test
    func `attempted zero window stays blocked until the reattempt interval`() {
        let snapshot = self.snapshot(session: 0, weekly: 30)
        var state = CodexWarmupState()
        state.recordAttempt(state.candidates(in: snapshot, now: self.now), at: self.now)
        #expect(state.candidates(
            in: snapshot, now: self.now.addingTimeInterval(CodexWarmupState.reattemptInterval - 1)).isEmpty)
        #expect(!state.candidates(
            in: snapshot, now: self.now.addingTimeInterval(CodexWarmupState.reattemptInterval)).isEmpty)
    }

    @Test
    func `official early reset is eligible at the next hourly check`() {
        var state = CodexWarmupState()
        let before = self.snapshot(session: 0, weekly: 30, reset: self.now.addingTimeInterval(18000))
        state.recordAttempt(state.candidates(in: before, now: self.now), at: self.now)
        let nextHour = self.now.addingTimeInterval(3600)
        let after = self.snapshot(session: 0, weekly: 30, reset: nextHour.addingTimeInterval(18000))
        #expect(!state.candidates(in: after, now: nextHour).isEmpty)
    }

    @Test
    func `post send zero rounded quota does not cause repeated activation`() {
        var state = CodexWarmupState()
        let after = self.snapshot(session: 0, weekly: 0, reset: self.now.addingTimeInterval(18000))
        state.recordVerification(after)
        #expect(state.candidates(in: after, now: self.now.addingTimeInterval(7200)).isEmpty)
    }

    @Test
    func `sending alone does not prove that countdown advanced`() {
        let before = self.snapshot(session: 0, weekly: 30, reset: self.now)
        #expect(!CodexWarmupState.countdownAdvanced(before: before, after: before, now: self.now))
        let after = self.snapshot(session: 0, weekly: 30, reset: self.now.addingTimeInterval(18000))
        #expect(CodexWarmupState.countdownAdvanced(before: before, after: after, now: self.now))
    }

    @Test
    func `helper queues three future hourly wakes across day boundaries`() {
        let now = Date(timeIntervalSince1970: 86399)
        #expect(HourlyWakeSchedule.dates(after: now).map(\.timeIntervalSince1970) == [86400, 90000, 93600])
        #expect(HourlyWakeSchedule.dates(after: Date(timeIntervalSince1970: 86400)).first ==
            Date(timeIntervalSince1970: 90000))
    }

    @Test
    func `warmup does not inherit project rules or enabled tools`() {
        let arguments = CodexWarmupClient.arguments(instructionsPathJSON: "\"/tmp/instructions.txt\"")
        for required in [
            "--ignore-user-config",
            "--ignore-rules",
            "--ephemeral",
            "read-only",
            "features.shell_tool=false",
            "features.apps=false",
            "forced_login_method=\"chatgpt\"",
        ] {
            #expect(arguments.contains(required))
        }
    }

    @Test
    func `turn needs completion and an actual assistant response`() {
        #expect(!CodexWarmupClient.hasCompletedTurn("{\"type\":\"turn.completed\"}"))
        #expect(!CodexWarmupClient.hasCompletedTurn("{\"type\":\"turn.failed\"}"))
        #expect(CodexWarmupClient.hasCompletedTurn("""
        {"type":"item.completed","item":{"type":"agent_message","text":"OK"}}
        {"type":"turn.completed"}
        """))
    }

    private func snapshot(session: Double, weekly: Double, reset: Date? = Date(timeIntervalSince1970: 110_000))
        -> UsageSnapshot
    {
        UsageSnapshot(
            primary: RateWindow(usedPercent: session, windowMinutes: 300, resetsAt: reset, resetDescription: nil),
            secondary: RateWindow(usedPercent: weekly, windowMinutes: 10080, resetsAt: reset, resetDescription: nil),
            updatedAt: self.now)
    }
}
