import Foundation
import os.lock

/// Preallocated SPSC-ish ring for EP 0x81. USB callback only memcpy + unfair lock.
final class VideoByteRing: @unchecked Sendable {
    private var unfair = os_unfair_lock()
    private let waitLock = NSCondition()
    private let slotSize: Int
    private let slotCount: Int
    private let storage: UnsafeMutablePointer<UInt8>
    private var lengths: UnsafeMutablePointer<Int32>
    /// Drain copies here under lock so the USB writer can reuse the slot immediately.
    private let drainScratch: UnsafeMutablePointer<UInt8>
    private var head = 0
    private var tail = 0
    private var count = 0
    private var overflowed = false
    private var waiting = false

    init(slotCount: Int = 2048, slotSize: Int = SC.videoUrbSize) {
        self.slotCount = slotCount
        self.slotSize = slotSize
        storage = .allocate(capacity: slotCount * slotSize)
        lengths = .allocate(capacity: slotCount)
        lengths.initialize(repeating: 0, count: slotCount)
        drainScratch = .allocate(capacity: slotSize)
    }

    deinit {
        storage.deallocate()
        lengths.deallocate()
        drainScratch.deallocate()
    }

    @discardableResult
    func write(bytes: UnsafeRawPointer, length: Int) -> Bool {
        let n = min(length, slotSize)
        guard n > 0 else { return true }
        os_unfair_lock_lock(&unfair)
        if count == slotCount {
            lengths[tail] = 0
            tail = (tail + 1) % slotCount
            count -= 1
            overflowed = true
        }
        let dest = storage.advanced(by: head * slotSize)
        dest.update(from: bytes.assumingMemoryBound(to: UInt8.self), count: n)
        lengths[head] = Int32(n)
        head = (head + 1) % slotCount
        count += 1
        let wake = waiting
        os_unfair_lock_unlock(&unfair)
        if wake {
            waitLock.lock()
            waitLock.signal()
            waitLock.unlock()
        }
        return true
    }

    func takeOverflow() -> Bool {
        os_unfair_lock_lock(&unfair)
        let v = overflowed
        overflowed = false
        os_unfair_lock_unlock(&unfair)
        return v
    }

    /// Drop queued slots (e.g. while blocked on SiI/audio setup).
    @discardableResult
    func discardAll() -> Int {
        os_unfair_lock_lock(&unfair)
        let n = count
        head = 0
        tail = 0
        count = 0
        overflowed = false
        os_unfair_lock_unlock(&unfair)
        return n
    }

    /// Claim up to `maxCount` slots; copy under lock, then invoke `body` on the copy.
    func drain(maxCount: Int, body: (UnsafeRawBufferPointer) -> Void) -> Int {
        var n = 0
        while n < maxCount {
            os_unfair_lock_lock(&unfair)
            guard count > 0 else {
                os_unfair_lock_unlock(&unfair)
                break
            }
            let idx = tail
            let len = Int(lengths[idx])
            if len > 0 {
                let src = storage.advanced(by: idx * slotSize)
                drainScratch.update(from: src, count: len)
            }
            lengths[idx] = 0
            tail = (tail + 1) % slotCount
            count -= 1
            os_unfair_lock_unlock(&unfair)

            if len > 0 {
                body(UnsafeRawBufferPointer(start: drainScratch, count: len))
            }
            n += 1
        }
        return n
    }

    func wait(timeout: TimeInterval) {
        waitLock.lock()
        os_unfair_lock_lock(&unfair)
        let empty = count == 0
        if empty { waiting = true }
        os_unfair_lock_unlock(&unfair)
        if empty {
            _ = waitLock.wait(until: Date().addingTimeInterval(timeout))
            os_unfair_lock_lock(&unfair)
            waiting = false
            os_unfair_lock_unlock(&unfair)
        }
        waitLock.unlock()
    }
}
