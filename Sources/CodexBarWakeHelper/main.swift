import CodexBarWakeSupport
import Foundation
import OSLog

// No IPC, shell execution, credentials, user paths or user-supplied schedule parameters.
// SMAppService owns launch and administrator approval. SIGTERM removes only our events.
guard geteuid() == 0 else {
    fputs("Hourly wake scheduling requires administrator approval.\n", stderr)
    exit(1)
}

let logger = Logger(subsystem: HourlyWakeSchedule.owner, category: "schedule")
let timer = DispatchSource.makeTimerSource(queue: .main)
timer.schedule(deadline: .now(), repeating: 60)
timer.setEventHandler {
    if !HourlyWakeSchedule.replenish() { logger.error("Failed to schedule hourly wake") }
}

signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termination.setEventHandler {
    let cancelled = HourlyWakeSchedule.cancel()
    if !cancelled { logger.error("Could not cancel all CodexBar wake events") }
    exit(cancelled ? 0 : 1)
}

timer.resume()
termination.resume()
dispatchMain()
