import Foundation

@main
enum NativeWindowStateTests {
    static func testVirtualRecovery() {
        var recovery = LCVirtualWindowRecovery()
        let first = "game#A", second = "game#B"
        let failed = recovery.beginLaunch(key: first)
        precondition(!recovery.exited(key: first, attempt: failed, allowRestart: true, now: 5))

        // Signing and the extension request can take much longer than the guest lives.
        let short = recovery.beginLaunch(key: first)
        recovery.initialized(key: first, attempt: short, now: 20)
        precondition(!recovery.exited(key: first, attempt: short, allowRestart: true, now: 21.9))
        let manual = recovery.beginLaunch(key: first)
        recovery.initialized(key: first, attempt: manual, now: 22)
        precondition(!recovery.exited(key: first, attempt: manual, allowRestart: false, now: 30))

        let old = recovery.beginLaunch(key: first)
        recovery.initialized(key: first, attempt: old, now: 31)
        precondition(recovery.exited(key: first, attempt: old, allowRestart: true, now: 33))
        precondition(!recovery.exited(key: first, attempt: old, allowRestart: true, now: 33))
        precondition(recovery.isPending(key: first, attempt: old))
        let replacement = recovery.beginLaunch(key: first)
        precondition(!recovery.isPending(key: first, attempt: old))
        recovery.clearPending(key: first, attempt: old)
        recovery.initialized(key: first, attempt: old, now: 34)
        precondition(!recovery.exited(key: first, attempt: old, allowRestart: true, now: 38))
        recovery.initialized(key: first, attempt: replacement, now: 45)
        precondition(!recovery.exited(key: first, attempt: replacement, allowRestart: true, now: 46))

        // Each replacement controller inherits only its own account's rolling budget.
        for index in 0..<3 {
            let start = 50 + Double(index * 5)
            let attempt = recovery.beginLaunch(key: first)
            recovery.initialized(key: first, attempt: attempt, now: start)
            precondition(recovery.exited(key: first, attempt: attempt, allowRestart: true, now: start + 3))
        }
        let fourth = recovery.beginLaunch(key: first)
        let other = recovery.beginLaunch(key: second)
        recovery.initialized(key: first, attempt: fourth, now: 65)
        recovery.initialized(key: second, attempt: other, now: 65)
        precondition(recovery.exited(key: second, attempt: other, allowRestart: true, now: 68))
        precondition(!recovery.exited(key: first, attempt: fourth, allowRestart: true, now: 68))
        precondition(recovery.isPending(key: second, attempt: other))
        recovery.clearPending(key: second, attempt: other)
        precondition(!recovery.isPending(key: second, attempt: other))
    }

    static func main() {
        testVirtualRecovery()
        var state = LCWindowLaunchState()
        let first = state.attempt
        precondition(state.initialized(attempt: first, succeeded: true, now: 0))
        precondition(!state.initialized(attempt: first, succeeded: true, now: 1))
        precondition(state.exited(attempt: first, now: 10))
        precondition(state.reserveAutomaticRestart(now: 10))
        precondition(!state.reserveAutomaticRestart(now: 10.5))
        state.beginLaunch()
        precondition(!state.exited(attempt: first, now: 11))
        precondition(!state.initialized(attempt: first, succeeded: false, now: 11))
        precondition(state.phase == .launching)

        // A failed launch and an immediate crash leave a manual retry screen.
        precondition(state.initialized(attempt: state.attempt, succeeded: false, now: 12))
        precondition(!state.reserveAutomaticRestart(now: 20))
        state.beginLaunch()
        state.initialized(attempt: state.attempt, succeeded: true, now: 21)
        state.exited(attempt: state.attempt, now: 22)
        precondition(!state.reserveAutomaticRestart(now: 25))

        // A repeated crash after startup must also stop, without disabling a manual retry.
        state.resetAutomaticRestarts()
        for index in 0..<4 {
            state.beginLaunch()
            state.initialized(attempt: state.attempt, succeeded: true, now: Double(index * 4))
            state.exited(attempt: state.attempt, now: Double(index * 4 + 3))
            precondition(state.reserveAutomaticRestart(now: Double(index * 4 + 3)) == (index < 3))
        }
        precondition(state.reserveAutomaticRestart(now: 70))
        state.close()
        precondition(!state.exited(attempt: state.attempt, now: 75))
        precondition(!state.reserveAutomaticRestart(now: 75))
        state.resetAutomaticRestarts()
        state.beginLaunch()
        precondition(state.initialized(attempt: state.attempt, succeeded: true, now: 80))
        let oldRequest = UUID(), newRequest = UUID()
        MultitaskManager.registerMultitaskContainer(container: "guest", request: oldRequest)
        MultitaskManager.registerMultitaskContainer(container: "guest", request: newRequest)
        MultitaskManager.unregisterMultitaskContainer(container: "guest", request: oldRequest)
        precondition(MultitaskManager.isUsing(container: "guest"))
        MultitaskManager.unregisterMultitaskContainer(container: "guest", request: newRequest)
        precondition(!MultitaskManager.isMultitasking())

        DispatchQueue.concurrentPerform(iterations: 64) { index in
            let container = "guest-\(index)"
            let request = UUID()
            MultitaskManager.registerMultitaskContainer(container: container, request: request)
            precondition(MultitaskManager.isUsing(container: container))
            _ = MultitaskManager.isMultitasking()
            MultitaskManager.unregisterMultitaskContainer(container: container, request: request)
        }
        precondition(!MultitaskManager.isMultitasking())
        print("Native and virtual window recovery tests passed (account isolation, stale callbacks, manual close, startup failures and crash loops).")
    }
}
