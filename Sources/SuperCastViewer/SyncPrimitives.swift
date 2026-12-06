import Foundation

final class StopBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

final class LoopGate: @unchecked Sendable {
    private let cond = NSCondition()
    private var running = false

    func markRunning(_ value: Bool) {
        cond.lock()
        running = value
        if !value { cond.broadcast() }
        cond.unlock()
    }

    @discardableResult
    func waitIdle(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock()
        defer { cond.unlock() }
        while running {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            _ = cond.wait(until: Date().addingTimeInterval(min(remaining, 0.2)))
        }
        return true
    }
}

final class VideoByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return total
    }
    func add(_ n: Int) {
        lock.lock(); total += n; lock.unlock()
    }
}
