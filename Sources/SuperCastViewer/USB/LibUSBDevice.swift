import Foundation
import CLibUSB

enum USBError: Error, LocalizedError {
    case notFound
    case openFailed(Int32)
    case claimFailed(Int32)
    case transferFailed(String)
    case timeout
    case proto(String)

    var errorDescription: String? {
        switch self {
        case .notFound: return "SuperCast U6T (04B4:00F6) not found — use a USB3 port"
        case .openFailed(let c): return "USB open failed (\(c))"
        case .claimFailed(let c): return "USB claim failed (\(c))"
        case .transferFailed(let m): return m
        case .timeout: return "USB timeout"
        case .proto(let m): return m
        }
    }
}

/// Owns one claimed libusb handle + event thread.
/// EP 0x84 uses async multi-URB pump (same model as Python `stream('evt', …)`).
/// Other endpoints use serialized sync bulk transfers.
final class LibUSBDevice {
    private var ctx: OpaquePointer?
    private var handle: OpaquePointer?
    private var claimed = false
    private var eventLoop: EventLoopControl?
    private let ioLock = NSLock()
    private var closed = false

    private var evtBox: EvtPumpBox?
    private var logBox: EvtPumpBox?
    private var videoBox: EvtPumpBox?
    private var audioBox: EvtPumpBox?

    init(vid: UInt16 = SC.vid, pid: UInt16 = SC.pid) throws {
        var rawCtx: OpaquePointer?
        let rc = libusb_init(&rawCtx)
        guard rc == 0, let openedCtx = rawCtx else { throw USBError.openFailed(rc) }
        ctx = openedCtx

        guard let opened = libusb_open_device_with_vid_pid(openedCtx, vid, pid) else {
            throw USBError.notFound
        }
        handle = opened

        // Ensure active configuration (macOS sometimes leaves unset).
        var conf: Int32 = 0
        if libusb_get_configuration(opened, &conf) == 0 {
            DebugLog.line("usb: configuration=\(conf)")
            if conf == 0 {
                let sc = libusb_set_configuration(opened, 1)
                DebugLog.line("usb: set_configuration(1) rc=\(sc)")
            }
        }

        _ = libusb_set_auto_detach_kernel_driver(opened, 1)
        let claim = libusb_claim_interface(opened, 0)
        guard claim == 0 else { throw USBError.claimFailed(claim) }
        claimed = true

        if let dev = libusb_get_device(opened) {
            let speed = libusb_get_device_speed(dev)
            let name: String
            switch speed {
            case 1: name = "LOW"
            case 2: name = "FULL"
            case 3: name = "HIGH"
            case 4: name = "SUPER"
            case 5: name = "SUPER_PLUS"
            default: name = "unknown(\(speed))"
            }
            DebugLog.line("usb: opened 04B4:00F6 speed=\(name)")
            if speed != 4 && speed != 5 {
                DebugLog.line("usb: WARNING not SuperSpeed — FX3 endpoints may be inert")
            }
        }
        startEventThread()
    }

    deinit {
        close()
    }

    /// Deterministic teardown: cancel every URB (while the event thread is still
    /// alive to reap the cancellations), join the event thread, release IF0,
    /// close the handle and exit the context. Safe to call more than once.
    func close() {
        if closed { return }
        closed = true
        stopVideoPump()
        stopAudioPump()
        stopEvtPump()
        stopLogPump()
        stopEventThread()
        ioLock.lock()
        if let handle {
            if claimed {
                _ = libusb_release_interface(handle, 0)
                claimed = false
            }
            libusb_close(handle)
            self.handle = nil
        }
        ioLock.unlock()
        if let ctx {
            libusb_exit(ctx)
            self.ctx = nil
        }
        DebugLog.line("usb: closed")
    }

    private func startEventThread() {
        guard let ctx, eventLoop == nil else { return }
        let control = EventLoopControl()
        eventLoop = control
        // Capture only ctx + control (never self) so deinit can't run on this thread.
        let thread = Thread {
            while control.running {
                // Short poll — long timeouts add jitter under high URB rates.
                var tv = timeval(tv_sec: 0, tv_usec: 1_000)
                _ = libusb_handle_events_timeout_completed(ctx, &tv, nil)
            }
            control.done.signal()
        }
        thread.name = "libusb-events"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func stopEventThread() {
        guard let control = eventLoop else { return }
        eventLoop = nil
        control.running = false
        if let ctx { libusb_interrupt_event_handler(ctx) }
        if control.done.wait(timeout: .now() + 1.0) == .timedOut {
            DebugLog.line("usb: WARN event thread did not exit within 1s")
        }
    }

    private func requireHandle() throws -> OpaquePointer {
        guard let handle else { throw USBError.openFailed(-1) }
        return handle
    }

    func clearHalt(_ ep: UInt8) {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard let handle else { return }
        _ = libusb_clear_halt(handle, ep)
    }

    /// Hard USB reset — needed when McCmd OUT (0x05) itself times out (FX3 wedged).
    /// Cancels pumps, resets bus, re-claims interface 0.
    /// Note: does NOT revive a dead FPGA RoseReg reply path — that needs a power cycle.
    func resetDevice() throws {
        stopVideoPump()
        stopAudioPump()
        stopEvtPump()
        stopLogPump()
        ioLock.lock()
        guard let handle else {
            ioLock.unlock()
            throw USBError.openFailed(-1)
        }
        if claimed {
            _ = libusb_release_interface(handle, 0)
            claimed = false
        }
        let rc = libusb_reset_device(handle)
        DebugLog.line("usb: reset_device rc=\(rc)")
        _ = libusb_set_auto_detach_kernel_driver(handle, 1)
        var conf: Int32 = 0
        if libusb_get_configuration(handle, &conf) == 0, conf == 0 {
            _ = libusb_set_configuration(handle, 1)
        }
        let claim = libusb_claim_interface(handle, 0)
        if claim == 0 { claimed = true }
        ioLock.unlock()
        guard claim == 0 else { throw USBError.claimFailed(claim) }
        // FX3 needs a long settle after bus reset before McCmd responds.
        Thread.sleep(forTimeInterval: 1.5)
    }

    /// Close and reopen the same VID/PID — cleaner than reset when EP 0x84 is AD-wedged.
    func reopen(vid: UInt16 = SC.vid, pid: UInt16 = SC.pid) throws {
        stopVideoPump()
        stopAudioPump()
        stopEvtPump()
        stopLogPump()
        stopEventThread()
        ioLock.lock()
        if let handle {
            if claimed {
                _ = libusb_release_interface(handle, 0)
                claimed = false
            }
            libusb_close(handle)
            self.handle = nil
        }
        ioLock.unlock()
        Thread.sleep(forTimeInterval: 0.4)

        guard let openedCtx = ctx else { throw USBError.openFailed(-1) }
        guard let opened = libusb_open_device_with_vid_pid(openedCtx, vid, pid) else {
            throw USBError.notFound
        }
        ioLock.lock()
        handle = opened
        var conf: Int32 = 0
        if libusb_get_configuration(opened, &conf) == 0, conf == 0 {
            _ = libusb_set_configuration(opened, 1)
        }
        _ = libusb_set_auto_detach_kernel_driver(opened, 1)
        let claim = libusb_claim_interface(opened, 0)
        if claim == 0 { claimed = true }
        ioLock.unlock()
        guard claim == 0 else { throw USBError.claimFailed(claim) }
        startEventThread()
        DebugLog.line("usb: reopen OK")
        Thread.sleep(forTimeInterval: 0.5)
    }

    // MARK: - Async EP pumps (0x84 / 0x88)

    /// Keep `count` bulk IN URBs posted on EP (Python: 16 × 1024 on 0x84).
    func startEvtPump(handler: @escaping (Data) -> Void) throws {
        try startEvtPump(handler: handler, rawHandler: nil)
    }

    func startEvtPump(
        handler: ((Data) -> Void)? = nil,
        rawHandler: ((UnsafePointer<UInt8>, Int) -> Void)? = nil
    ) throws {
        stopEvtPump()
        let handle = try requireHandle()
        let box = EvtPumpBox(
            label: "evt",
            handler: handler ?? { _ in },
            rawHandler: rawHandler
        )
        evtBox = box
        try box.start(handle: handle, endpoint: SC.epEvt, count: 32, size: 1024)
    }

    func stopEvtPump() {
        evtBox?.stop()
        evtBox = nil
    }

    func startLogPump(handler: @escaping (Data) -> Void) throws {
        stopLogPump()
        let handle = try requireHandle()
        let box = EvtPumpBox(label: "log", handler: handler)
        logBox = box
        try box.start(handle: handle, endpoint: SC.epLog, count: 4, size: 4096)
    }

    func stopLogPump() {
        logBox?.stop()
        logBox = nil
    }

    /// Post video URBs before arming. Prefer `rawHandler` (no per-URB `Data` alloc).
    func startVideoPump(
        handler: ((Data) -> Void)? = nil,
        rawHandler: ((UnsafePointer<UInt8>, Int) -> Void)? = nil
    ) throws {
        stopVideoPump()
        let handle = try requireHandle()
        let box = EvtPumpBox(label: "video", handler: handler ?? { _ in }, rawHandler: rawHandler)
        videoBox = box
        try box.start(
            handle: handle,
            endpoint: SC.epVideo,
            count: SC.videoUrbCount,
            size: SC.videoUrbSize
        )
    }

    func stopVideoPump() {
        videoBox?.stop()
        videoBox = nil
    }

    /// Post audio URBs on EP 0x83 before/alongside armAudio.
    func startAudioPump(
        handler: ((Data) -> Void)? = nil,
        rawHandler: ((UnsafePointer<UInt8>, Int) -> Void)? = nil
    ) throws {
        stopAudioPump()
        let handle = try requireHandle()
        let box = EvtPumpBox(label: "audio", handler: handler ?? { _ in }, rawHandler: rawHandler)
        audioBox = box
        try box.start(
            handle: handle,
            endpoint: SC.epAudio,
            count: SC.audioUrbCount,
            size: SC.audioUrbSize
        )
    }

    func stopAudioPump() {
        audioBox?.stop()
        audioBox = nil
    }

    // MARK: - Sync bulk (McCmd / RoseReg OUT; never EP 0x81 while pump live)

    @discardableResult
    func bulkWrite(ep: UInt8, data: Data, timeoutMs: UInt32 = 250) throws -> Int {
        ioLock.lock()
        defer { ioLock.unlock() }
        let handle = try requireHandle()
        return try data.withUnsafeBytes { raw -> Int in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            var transferred: Int32 = 0
            let rc = libusb_bulk_transfer(
                handle, ep, UnsafeMutablePointer(mutating: ptr), Int32(data.count),
                &transferred, timeoutMs
            )
            if rc == LIBUSB_ERROR_TIMEOUT.rawValue {
                DebugLog.line(String(format: "bulkWrite EP 0x%02X TIMEOUT", ep))
                throw USBError.timeout
            }
            guard rc == 0 else {
                DebugLog.line(String(format: "bulkWrite EP 0x%02X rc=%d", ep, rc))
                throw USBError.transferFailed("bulkWrite EP 0x\(String(ep, radix: 16)) rc=\(rc)")
            }
            return Int(transferred)
        }
    }

    func bulkRead(ep: UInt8, maxLength: Int, timeoutMs: UInt32 = 100) throws -> Data {
        precondition(ep != SC.epEvt || evtBox == nil, "use async evt pump for EP 0x84")
        precondition(ep != SC.epVideo || videoBox == nil, "use async video pump for EP 0x81")
        ioLock.lock()
        defer { ioLock.unlock() }
        let handle = try requireHandle()
        // Avoid LIBUSB_ERROR_OVERFLOW (-8): length must be a multiple of wMaxPacketSize.
        let pkt = 1024
        let len = max(((maxLength + pkt - 1) / pkt) * pkt, pkt)
        var buf = [UInt8](repeating: 0, count: len)
        var transferred: Int32 = 0
        let rc = buf.withUnsafeMutableBufferPointer { ptr in
            libusb_bulk_transfer(
                handle, ep, ptr.baseAddress, Int32(len),
                &transferred, timeoutMs
            )
        }
        if rc == LIBUSB_ERROR_TIMEOUT.rawValue { throw USBError.timeout }
        guard rc == 0 else {
            throw USBError.transferFailed("bulkRead EP 0x\(String(ep, radix: 16)) rc=\(rc)")
        }
        return Data(buf.prefix(Int(transferred)))
    }
}

// MARK: - Async URB pump

final class EventLoopControl: @unchecked Sendable {
    private let lock = NSLock()
    private var _running = true
    let done = DispatchSemaphore(value: 0)
    var running: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _running }
        set { lock.lock(); _running = newValue; lock.unlock() }
    }
}

/// Keeps N bulk IN transfers posted on one endpoint.
///
/// Teardown contract (the old version slept 150 ms and then freed transfers that
/// could still be in flight → use-after-free / URBs left posted in the kernel,
/// which is one way the U6T ended up wedged after quitting):
///   * `alive` and every resubmit are decided under `lock`, and `stop()` flips
///     `alive` + cancels under the same lock, so nothing is resubmitted after cancel.
///   * `inFlight` counts transfers the kernel still owns; `stop()` waits for 0.
///   * If the wait times out, buffers are leaked on purpose (never freed while live).
private final class EvtPumpBox {
    let handler: (Data) -> Void
    let rawHandler: ((UnsafePointer<UInt8>, Int) -> Void)?
    private let cond = NSCondition()
    private var alive = false
    private var inFlight = 0
    private var transfers: [UnsafeMutablePointer<libusb_transfer>] = []
    private var buffers: [UnsafeMutablePointer<UInt8>] = []
    private var errLogLeft = 12
    private let label: String
    /// Boxes whose transfers never drained — kept alive so late callbacks stay valid.
    private static var graveyard: [EvtPumpBox] = []
    private static let graveyardLock = NSLock()

    init(
        label: String = "pump",
        handler: @escaping (Data) -> Void,
        rawHandler: ((UnsafePointer<UInt8>, Int) -> Void)? = nil
    ) {
        self.label = label
        self.handler = handler
        self.rawHandler = rawHandler
    }

    func start(handle: OpaquePointer, endpoint: UInt8, count: Int, size: Int) throws {
        cond.lock()
        alive = true
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var failure: Error?
        for _ in 0 ..< count {
            guard let transfer = libusb_alloc_transfer(0) else {
                failure = USBError.openFailed(-1)
                break
            }
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
            buffers.append(buf)
            transfers.append(transfer)
            // libusb_fill_bulk_transfer is static-inline — fill fields manually for Swift.
            transfer.pointee.dev_handle = handle
            transfer.pointee.flags = 0
            transfer.pointee.endpoint = endpoint
            transfer.pointee.type = UInt8(LIBUSB_TRANSFER_TYPE_BULK.rawValue)
            transfer.pointee.timeout = 0
            transfer.pointee.length = Int32(size)
            transfer.pointee.actual_length = 0
            transfer.pointee.callback = EvtPumpBox.cCallback
            transfer.pointee.user_data = selfPtr
            transfer.pointee.buffer = buf
            transfer.pointee.num_iso_packets = 0
            let rc = libusb_submit_transfer(transfer)
            if rc != 0 {
                failure = USBError.transferFailed("submit EP 0x\(String(endpoint, radix: 16)) rc=\(rc)")
                break
            }
            inFlight += 1
        }
        cond.unlock()
        if let failure {
            stop()
            throw failure
        }
    }

    func stop() {
        cond.lock()
        alive = false
        for t in transfers {
            _ = libusb_cancel_transfer(t)
        }
        // Event thread reaps the cancellations; wait until the kernel owns none.
        let deadline = Date().addingTimeInterval(1.5)
        while inFlight > 0 {
            if !cond.wait(until: deadline) { break }
        }
        let leftover = inFlight
        if leftover == 0 {
            for t in transfers { libusb_free_transfer(t) }
            for b in buffers { b.deallocate() }
        }
        transfers.removeAll()
        buffers.removeAll()
        cond.unlock()
        if leftover > 0 {
            DebugLog.line("\(label): WARN \(leftover) URB(s) still in flight after cancel — leaking buffers")
            Self.graveyardLock.lock()
            Self.graveyard.append(self)
            Self.graveyardLock.unlock()
        }
    }

    private static let cCallback: libusb_transfer_cb_fn = { raw in
        guard let transfer = raw, let ud = transfer.pointee.user_data else { return }
        let box = Unmanaged<EvtPumpBox>.fromOpaque(ud).takeUnretainedValue()
        let status = transfer.pointee.status

        box.cond.lock()
        let alive = box.alive
        box.cond.unlock()

        // Copy/handle BEFORE resubmit — buffer is reused by the next IN.
        if alive, status == LIBUSB_TRANSFER_COMPLETED || status == LIBUSB_TRANSFER_OVERFLOW {
            let len = Int(transfer.pointee.actual_length)
            if len > 0, let buf = transfer.pointee.buffer {
                if let raw = box.rawHandler {
                    raw(buf, len)
                } else {
                    box.handler(Data(bytes: buf, count: len))
                }
            }
        } else if alive, status != LIBUSB_TRANSFER_CANCELLED {
            box.cond.lock()
            let left = box.errLogLeft
            if left > 0 { box.errLogLeft = left - 1 }
            box.cond.unlock()
            if left > 0 {
                DebugLog.line("\(box.label): transfer status=\(status) len=\(transfer.pointee.actual_length)")
            }
        }

        box.cond.lock()
        var resubmitted = false
        if box.alive, status != LIBUSB_TRANSFER_CANCELLED, status != LIBUSB_TRANSFER_NO_DEVICE {
            let rc = libusb_submit_transfer(transfer)
            if rc == 0 {
                resubmitted = true
            } else {
                DebugLog.line("\(box.label): resubmit rc=\(rc)")
            }
        }
        if !resubmitted {
            box.inFlight -= 1
            box.cond.broadcast()
        }
        box.cond.unlock()
    }
}

/// Thread-safe chunk ring for async EP 0x81 → capture loop.
/// On overflow: drop the whole queue (never splice mid-frame) and set `takeOverflow`.
final class VideoChunkQueue {
    private let lock = NSCondition()
    private var chunks: [Data] = []
    private let limit: Int
    private var overflowed = false

    init(limit: Int = 400) {
        self.limit = limit
    }

    func push(_ data: Data) {
        lock.lock()
        if chunks.count >= limit {
            chunks.removeAll(keepingCapacity: true)
            overflowed = true
        }
        chunks.append(data)
        lock.broadcast()
        lock.unlock()
    }

    /// True once if the ring had to discard (caller must resync assembler).
    func takeOverflow() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let v = overflowed
        overflowed = false
        return v
    }

    func pop(timeout: TimeInterval) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if chunks.isEmpty {
            _ = lock.wait(until: Date().addingTimeInterval(timeout))
        }
        guard !chunks.isEmpty else { return nil }
        return chunks.removeFirst()
    }

    func drain() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        let out = chunks
        chunks.removeAll(keepingCapacity: true)
        return out
    }
}
