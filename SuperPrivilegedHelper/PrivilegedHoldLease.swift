import Foundation

/// A heartbeat can renew an acknowledged hold, but can never create one.
/// Each feature has its own lease so unrelated activity cannot keep it enabled.
struct PrivilegedHoldLease {
    private(set) var isHeld = false
    private(set) var needsRestore = false
    private var lastHeartbeat: TimeInterval?

    mutating func acquire(at uptime: TimeInterval) {
        isHeld = true
        needsRestore = false
        lastHeartbeat = uptime
    }

    mutating func requestRestore() {
        isHeld = false
        needsRestore = true
        lastHeartbeat = nil
    }

    mutating func didRestore() {
        needsRestore = false
    }

    mutating func heartbeat(requested: Bool, at uptime: TimeInterval) {
        guard isHeld else { return }
        if requested {
            lastHeartbeat = uptime
        } else {
            requestRestore()
        }
    }

    mutating func expire(at uptime: TimeInterval, timeout: TimeInterval) {
        guard isHeld else { return }
        guard let lastHeartbeat, uptime >= lastHeartbeat,
              uptime - lastHeartbeat < timeout else {
            requestRestore()
            return
        }
    }

    mutating func resumeAfterSleep(at uptime: TimeInterval) {
        // Allow the app time to wake, without re-enabling a released hold.
        if isHeld { lastHeartbeat = uptime }
    }
}
