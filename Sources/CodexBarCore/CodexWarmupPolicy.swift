import Foundation

/// Persisted per account/workspace. An uncertain send is not retried in the same window
/// unless the window stays at zero past `reattemptInterval` (official mid-window resets
/// keep the same window identity, so time is the only usable signal).
public struct CodexWarmupState: Codable, Equatable, Sendable {
    /// An already-attempted zero window becomes eligible again after this interval. Official
    /// mid-window resets keep the same `resetsAt` identity, so per-window history alone can
    /// never notice them; the bound caps re-sends on an idle zero window at one per day.
    public static let reattemptInterval: TimeInterval = 24 * 3600

    public var attemptedWindows: Set<String> = []
    public var lastAttemptAt: Date?
    public var awaitingVerification = false
    public var lastUsed: [Double?] = []

    public init() {}

    public mutating func observe(_ snapshot: UsageSnapshot) {
        if self.awaitingVerification {
            // A send may have completed before a timeout/crash. Adopt its next observed window,
            // rather than treating the new reset timestamp as permission to send again.
            self.recordVerification(snapshot)
        } else {
            for (index, window) in [snapshot.primary, snapshot.secondary].enumerated() {
                guard let window, window.usedPercent == 0, self.lastUsed.indices.contains(index),
                      let prior = self.lastUsed[index], prior > 0 else { continue }
                let reset = window.resetsAt.map { String(Int($0.timeIntervalSince1970)) } ?? "inactive"
                self.attemptedWindows.remove("\(index):\(reset)")
            }
        }
        self.lastUsed = [snapshot.primary?.usedPercent, snapshot.secondary?.usedPercent].map {
            guard let value = $0, value.isFinite, value >= 0 else { return nil }
            return value
        }
    }

    /// - Parameter bypassingDedup: Manual warm-ups ignore the per-window attempt history and the
    ///   one-hour cooldown, but keep the window-validity gates (zero percent, real window, bounded usage).
    public func candidates(in snapshot: UsageSnapshot, now: Date, bypassingDedup: Bool = false) -> Set<String> {
        let windows = [snapshot.primary, snapshot.secondary].compactMap(\.self)
        guard !windows.isEmpty,
              !windows.contains(where: { !$0.usedPercent.isFinite || $0.usedPercent < 0 || $0.usedPercent >= 100 })
        else { return [] }
        // A minimum cooldown also bounds retries if the backend jitters its reset timestamp.
        if !bypassingDedup, let lastAttemptAt, now.timeIntervalSince(lastAttemptAt) < 3600 { return [] }
        return Set([snapshot.primary, snapshot.secondary].enumerated().compactMap { index, window in
            guard let window, !window.isSyntheticPlaceholder, window.usedPercent == 0,
                  let minutes = window.windowMinutes, minutes > 0 else { return nil }
            let reset = window.resetsAt.map { String(Int($0.timeIntervalSince1970)) } ?? "inactive"
            let key = "\(index):\(reset)"
            if !bypassingDedup, self.attemptedWindows.contains(key) {
                // The window was already attempted; allow a re-send only once the re-attempt
                // bound has passed (an official mid-window reset changes usage, not the key).
                guard let lastAttemptAt,
                      now.timeIntervalSince(lastAttemptAt) >= Self.reattemptInterval else { return nil }
            }
            return key
        })
    }

    public mutating func recordAttempt(_ keys: Set<String>, at date: Date) {
        // Old windows cannot recur normally; retain a bounded history for restart/clock-change protection.
        if self.attemptedWindows.count > 128 { self.attemptedWindows.removeAll() }
        self.attemptedWindows.formUnion(keys)
        self.lastAttemptAt = date
        self.awaitingVerification = true
    }

    public mutating func recordVerification(_ snapshot: UsageSnapshot) {
        self.awaitingVerification = false
        for (index, window) in [snapshot.primary, snapshot.secondary].enumerated() {
            guard let window else { continue }
            let reset = window.resetsAt.map { String(Int($0.timeIntervalSince1970)) } ?? "inactive"
            self.attemptedWindows.insert("\(index):\(reset)")
        }
    }

    public static func countdownAdvanced(before: UsageSnapshot, after: UsageSnapshot, now: Date) -> Bool {
        zip([before.primary, before.secondary], [after.primary, after.secondary]).contains { old, new in
            guard let new, let reset = new.resetsAt, reset > now else { return false }
            guard let oldReset = old?.resetsAt else { return true }
            return reset.timeIntervalSince(oldReset) > 1
        }
    }
}
