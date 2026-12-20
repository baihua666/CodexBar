import CodexBarCore
import ServiceManagement
import SwiftUI

struct PreferencesCodexWarmupSection: View {
    let accounts: [CodexVisibleAccount]
    @Bindable var coordinator: CodexWarmupCoordinator
    @State private var wakeService = CodexHourlyWakeService()

    var body: some View {
        Section {
            Text(L("warmup_description"))
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(self.accounts) { account in
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(account.displayName, isOn: Binding(
                        get: { self.coordinator.record(for: account)?.enabled ?? false },
                        set: { self.coordinator.setEnabled($0, account: account) }))
                        .disabled(account.workspaceAccountID == nil || self.coordinator.storageError != nil)
                    if let record = self.coordinator.record(for: account) {
                        HStack {
                            Button(L("warmup_now")) {
                                Task { await self.coordinator.warmUpNow(account) }
                            }
                            .disabled(
                                !record.enabled || self.coordinator.isRunning
                                    || self.coordinator.storageError != nil)
                            Spacer()
                        }
                        Text(record.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        if let date = record.lastCheck {
                            Text(date, style: .time).font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(record.history.suffix(5).reversed(), id: \.date) { event in
                            Text("\(event.date.formatted(date: .abbreviated, time: .shortened)) · \(event.status)")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            HStack {
                Button(L("warmup_check_only")) {
                    Task { await self.coordinator.check(force: true, sendMessages: false) }
                }
                Button(L("warmup_check_activate")) {
                    Task { await self.coordinator.check(force: true) }
                }
            }
            .disabled(self.coordinator.isRunning || self.coordinator.storageError != nil)
            Toggle(L("warmup_hourly_wake"), isOn: Binding(
                get: { self.wakeService.status == .enabled || self.wakeService.status == .requiresApproval },
                set: { enabled in Task { await self.wakeService.setEnabled(enabled) } }))
            Text(L("warmup_wake_description"))
                .font(.footnote).foregroundStyle(.secondary)
            if self.wakeService.status == .requiresApproval {
                Button(L("warmup_approve")) { self.wakeService.openApproval() }
            }
            if let date = self.wakeService.nextWake {
                Text(String(format: L("warmup_next_wake"), date.formatted())).font(.caption)
            }
            if !self.wakeService.message.isEmpty { Text(self.wakeService.message).foregroundStyle(.orange) }
            if let error = self.coordinator.storageError { Text(error).foregroundStyle(.red) }
        } header: {
            Text(L("warmup_title"))
        }
        .task { self.wakeService.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            self.wakeService.refresh()
        }
    }
}
