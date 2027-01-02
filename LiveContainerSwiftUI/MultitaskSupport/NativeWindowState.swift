import Foundation

// Each attempt owns its callbacks. A late completion from an old guest must
// never terminate or complete a replacement launched for the same account.
struct LCWindowLaunchState {
    enum Phase { case launching, running, terminated, closed }
    private(set) var phase: Phase = .launching
    private(set) var attempt = UUID()
    private(set) var startedAt: TimeInterval?
    private(set) var ranBeforeTermination = false
    private var automaticRestarts: [TimeInterval] = []
    private var recoveryAttempt: UUID?

    @discardableResult
    mutating func beginLaunch() -> UUID {
        attempt = UUID()
        phase = .launching
        startedAt = nil
        ranBeforeTermination = false
        return attempt
    }

    @discardableResult
    mutating func initialized(attempt: UUID, succeeded: Bool, now: TimeInterval) -> Bool {
        guard self.attempt == attempt, phase == .launching else { return false }
        phase = succeeded ? .running : .terminated
        startedAt = succeeded ? now : nil
        return true
    }

    @discardableResult
    mutating func exited(attempt: UUID, now: TimeInterval) -> Bool {
        guard self.attempt == attempt, phase == .launching || phase == .running else { return false }
        ranBeforeTermination = phase == .running && startedAt.map { now - $0 >= 2 } == true
        phase = .terminated
        return true
    }

    mutating func close() { phase = .closed }

    mutating func reserveAutomaticRestart(now: TimeInterval) -> Bool {
        guard phase == .terminated, ranBeforeTermination, recoveryAttempt != attempt else { return false }
        automaticRestarts.removeAll { now - $0 >= 60 }
        guard automaticRestarts.count < 3 else { return false }
        automaticRestarts.append(now)
        recoveryAttempt = attempt
        return true
    }

    mutating func resetAutomaticRestarts() {
        automaticRestarts.removeAll()
        recoveryAttempt = nil
    }
}

// Virtual controllers are replaced on every launch. Carry the restart budget
// across that handoff, and let only the exiting attempt own its queued restart.
struct LCVirtualWindowRecovery {
    private var windows: [String: LCWindowLaunchState] = [:]

    mutating func beginLaunch(key: String) -> UUID {
        windows[key, default: LCWindowLaunchState()].beginLaunch()
    }

    mutating func initialized(key: String, attempt: UUID, now: TimeInterval) {
        windows[key]?.initialized(attempt: attempt, succeeded: true, now: now)
    }

    mutating func exited(key: String, attempt: UUID, allowRestart: Bool, now: TimeInterval) -> Bool {
        guard var window = windows[key], window.exited(attempt: attempt, now: now) else { return false }
        guard allowRestart, window.reserveAutomaticRestart(now: now) else {
            windows.removeValue(forKey: key)
            return false
        }
        windows[key] = window
        return true
    }

    func isPending(key: String, attempt: UUID) -> Bool {
        guard let window = windows[key] else { return false }
        return window.attempt == attempt && window.phase == .terminated
    }

    mutating func clearPending(key: String, attempt: UUID) {
        if isPending(key: key, attempt: attempt) { windows.removeValue(forKey: key) }
    }
}
