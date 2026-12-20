import CodexBarWakeSupport
import Observation
import ServiceManagement

@MainActor
@Observable
final class CodexHourlyWakeService {
    static let plistName = "com.steipete.codexbar.hourly-wake.plist"
    private(set) var status: SMAppService.Status = .notRegistered
    private(set) var message = ""
    private(set) var nextWake: Date?

    func refresh() {
        self.status = SMAppService.daemon(plistName: Self.plistName).status
        // Approval can succeed out of band (System Settings toggle); drop stale failure text once enabled.
        if self.status == .enabled { self.message = "" }
        self.nextWake = HourlyWakeSchedule.scheduledDates().first { $0 > Date() }
    }

    func setEnabled(_ enabled: Bool) async {
        let service = SMAppService.daemon(plistName: Self.plistName)
        do {
            if enabled {
                try service.register()
            } else {
                try await service.unregister()
            }
            self.message = ""
        } catch {
            self.message = "Could not change hourly wake service. Check Background Items in System Settings."
        }
        self.refresh()
    }

    func openApproval() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
