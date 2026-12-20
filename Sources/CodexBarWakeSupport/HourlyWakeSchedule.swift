import Foundation
import IOKit.pwr_mgt

public enum HourlyWakeSchedule {
    public static let owner = "com.steipete.codexbar.hourly-wake"

    public static func dates(after now: Date) -> [Date] {
        let nextHour = (floor(now.timeIntervalSince1970 / 3600) + 1) * 3600
        return (0..<3).map { Date(timeIntervalSince1970: nextHour + Double($0) * 3600) }
    }

    public static func scheduledDates() -> [Date] {
        guard let events = IOPMCopyScheduledPowerEvents()?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return events.compactMap {
            guard $0[kIOPMPowerEventAppNameKey] as? String == Self.owner else { return nil }
            return $0[kIOPMPowerEventTimeKey] as? Date
        }.sorted()
    }

    /// Called only by the root helper. Never changes another application's wake schedule.
    public static func replenish(now: Date = Date()) -> Bool {
        let existing = self.scheduledDates()
        var success = true
        for date in self.dates(after: now) where !existing.contains(date) {
            if IOPMSchedulePowerEvent(date as CFDate, Self.owner as CFString, kIOPMAutoWake as CFString) !=
                kIOReturnSuccess
            {
                success = false
            }
        }
        return success
    }

    public static func cancel() -> Bool {
        var success = true
        for date in self.scheduledDates()
            where IOPMCancelScheduledPowerEvent(date as CFDate, Self.owner as CFString, kIOPMAutoWake as CFString)
            != kIOReturnSuccess
        {
            success = false
        }
        return success
    }
}
