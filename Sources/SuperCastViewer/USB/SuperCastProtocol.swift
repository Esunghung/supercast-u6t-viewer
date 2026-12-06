import Foundation

/// Host-side SuperCast protocol matching `u6t_test.py` / Windows SCastRU6.sys.
///
/// RoseReg replies + I2C completion arrive on EP 0x84 mixed with a high-rate
/// 0xAD junk flood. A continuously posted async URB pump (Python `stream('evt')`)
/// is required on macOS — same-thread sync polls miss completions.
final class SuperCastProtocol {
    private let usb: LibUSBDevice

    private let roseLock = NSRecursiveLock()
    private let roseCV = NSCondition()
    private var roseShadow: [UInt8: UInt32] = [:]
    private var lastRoseReg: UInt8?
    private var i2cDone = false
    private var bgStarted = false

    private(set) var fx3Log: [String] = []
    private(set) var evtBytes = 0
    private(set) var evt9B = 0
    private(set) var evtAD = 0
    private(set) var evtEv1 = 0
    /// At most one `libusb_reset_device` per `initDevice()` — repeated resets wedge McCmd.
    private var busResetUsed = false

    /// Fired on EP 0x84 0xAD bit0 (frame/field event). Capture loop uses for V-sync.
    var onFrameSOF: (() -> Void)?

    init(usb: LibUSBDevice) {
        self.usb = usb
    }

    private func throwIfCancelled(_ shouldCancel: () -> Bool) throws {
        if shouldCancel() { throw USBError.proto("중지됨") }
    }

    deinit {
        stopBackground()
    }

    // MARK: - Background EP 0x84 / 0x88

    func startLogPump() throws {
        // Discard on the libusb thread — never DebugLog here (AD/9B share the event thread).
        try usb.startLogPump { [weak self] data in
            guard let self else { return }
            for part in data.split(separator: 0) {
                if let s = String(bytes: part, encoding: .ascii), !s.isEmpty {
                    self.fx3Log.append(s)
                    if self.fx3Log.count > 64 {
                        self.fx3Log.removeFirst(self.fx3Log.count - 64)
                    }
                }
            }
        }
    }

    func startEvtPump() throws {
        // Raw path — avoid per-URB Data alloc on the libusb thread (AD flood is huge).
        try usb.startEvtPump(rawHandler: { [weak self] ptr, len in
            guard let self, len > 0 else { return }
            self.parseEvtRaw(ptr, len)
        })
        bgStarted = true
    }

    func startBackground() throws {
        guard !bgStarted else { return }
        try startEvtPump()
        try? startLogPump()
    }

    func stopBackground() {
        usb.stopEvtPump()
        usb.stopLogPump()
        bgStarted = false
    }

    func evtStats() -> String {
        "evtBytes=\(evtBytes) 9B=\(evt9B) AD=\(evtAD) fx3=\(fx3Log.count)"
    }

    private static func le32(_ data: Data, _ off: Int) -> UInt32 {
        UInt32(data[off])
            | UInt32(data[off + 1]) << 8
            | UInt32(data[off + 2]) << 16
            | UInt32(data[off + 3]) << 24
    }

    /// EP 0x84 dispatcher (driver 0x131dc): 16-byte records; only d0/d1 matter.
    private func parseEvt(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            parseEvtRaw(base, raw.count)
        }
    }

    private func parseEvtRaw(_ ptr: UnsafePointer<UInt8>, _ len: Int) {
        guard len >= 8 else { return }
        evtBytes += len
        var off = 0
        while off + 8 <= len {
            let d0 = UInt32(ptr[off])
                | UInt32(ptr[off + 1]) << 8
                | UInt32(ptr[off + 2]) << 16
                | UInt32(ptr[off + 3]) << 24
            let d1 = UInt32(ptr[off + 4])
                | UInt32(ptr[off + 5]) << 8
                | UInt32(ptr[off + 6]) << 16
                | UInt32(ptr[off + 7]) << 24
            let top = d0 >> 24
            if top == 0x9B {
                evt9B += 1
                let reg = UInt8(d0 & 0xFF)
                roseCV.lock()
                roseShadow[reg] = d1
                lastRoseReg = reg
                roseCV.broadcast()
                roseCV.unlock()
            } else if top == 0xAD {
                evtAD += 1
                if (d0 & 1) != 0 {
                    evtEv1 += 1
                    onFrameSOF?()
                }
                if (d0 & 4) != 0 {
                    roseCV.lock()
                    i2cDone = true
                    roseCV.broadcast()
                    roseCV.unlock()
                }
            }
            off += 16
            if len < 16 { break }
        }
    }

    // MARK: - McCmd / RoseReg

    func mccmd(_ bytes: [UInt8], expectReply: Bool = false, timeoutMs: UInt32 = 500) throws -> Data? {
        guard let op = bytes.first else { return nil }
        let allowed: Set<UInt8> = [0x30, 0x0B, 0xDE]
        if op == 0x0A { throw USBError.proto("McCmd 0x0A forbidden (boot EEPROM write)") }
        guard allowed.contains(op) else {
            throw USBError.proto("McCmd 0x\(String(op, radix: 16)) not a wire opcode")
        }
        if expectReply {
            while true {
                do { _ = try usb.bulkRead(ep: SC.epMcIn, maxLength: 64, timeoutMs: 20) }
                catch { break }
            }
        }
        let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        DebugLog.line("McCmd → \(hex)")
        try usb.bulkWrite(ep: SC.epMcOut, data: Data(bytes), timeoutMs: 250)
        guard expectReply else { return nil }
        let reply = try usb.bulkRead(ep: SC.epMcIn, maxLength: 1024, timeoutMs: timeoutMs)
        DebugLog.line("McCmd ← \(reply.map { String(format: "%02X", $0) }.joined(separator: " "))")
        return reply
    }

    func regWrite(_ reg: UInt8, _ value: UInt32) throws {
        var pkt = Data(count: 8)
        pkt.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(littleEndian: 0x8A01_0000 | UInt32(reg)), as: UInt32.self)
            raw.storeBytes(of: UInt32(littleEndian: value), toByteOffset: 4, as: UInt32.self)
        }
        roseLock.lock()
        defer { roseLock.unlock() }
        DebugLog.line(String(format: "W reg[%02X] = %08X  hex=%@", reg, value, pkt.hexDump))
        try usb.bulkWrite(ep: SC.epReg, data: pkt, timeoutMs: 250)
    }

    func regRead(_ reg: UInt8, timeout: TimeInterval = 0.30) throws -> UInt32 {
        roseLock.lock()
        defer { roseLock.unlock() }

        roseCV.lock()
        lastRoseReg = nil
        roseShadow[reg] = nil
        roseCV.unlock()

        var pkt = Data(count: 4)
        pkt.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(littleEndian: 0x9B01_0000 | UInt32(reg)), as: UInt32.self)
        }
        DebugLog.line(String(format: "R reg[%02X] …  hex=%@  before %@", reg, pkt.hexDump, evtStats()))
        try usb.bulkWrite(ep: SC.epReg, data: pkt, timeoutMs: 250)

        let deadline = Date().addingTimeInterval(max(timeout, 0.80))
        roseCV.lock()
        while true {
            if let v = roseShadow[reg] {
                roseCV.unlock()
                DebugLog.line(String(format: "R reg[%02X] = %08X  %@", reg, v, evtStats()))
                return v
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                roseCV.unlock()
                DebugLog.line(String(format: "R reg[%02X] TIMEOUT  %@", reg, evtStats()))
                throw USBError.proto("RoseReg read 0x\(String(format: "%02X", reg)) timeout")
            }
            _ = roseCV.wait(until: Date().addingTimeInterval(min(remaining, 0.02)))
        }
    }

    // MARK: - I2C / SiI (FPGA master via RoseReg 0x06..0x0F)

    private func i2cTrigger(dev: UInt8, n: Int, stop: Bool, ddc: Bool) -> UInt32 {
        var v: UInt32 = 0xC000_0000 | UInt32(n << 24) | UInt32(dev) << 16
        if stop { v |= 1 << 29 }
        if ddc { v |= 1 << 15 }
        return v
    }

    /// Match Python `_i2c_run`: write trigger, wait ≤50ms for AD bit2, always read 0x0B.
    private func i2cRun(_ trig: UInt32) throws -> UInt32 {
        // Caller holds roseLock.
        roseCV.lock()
        i2cDone = false
        roseCV.unlock()

        var pkt = Data(count: 8)
        pkt.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(littleEndian: 0x8A01_0000 | 0x06), as: UInt32.self)
            raw.storeBytes(of: UInt32(littleEndian: trig), toByteOffset: 4, as: UInt32.self)
        }
        try usb.bulkWrite(ep: SC.epReg, data: pkt, timeoutMs: 250)

        roseCV.lock()
        if !i2cDone {
            _ = roseCV.wait(until: Date().addingTimeInterval(0.05))
        }
        roseCV.unlock()

        // Always read status — Python does this even when AD wait times out.
        return try regReadUnlocked(0x0B, timeout: 0.30)
    }

    /// `regRead` without taking roseLock (caller already holds it).
    private func regReadUnlocked(_ reg: UInt8, timeout: TimeInterval) throws -> UInt32 {
        roseCV.lock()
        lastRoseReg = nil
        roseCV.unlock()

        var pkt = Data(count: 4)
        pkt.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(littleEndian: 0x9B01_0000 | UInt32(reg)), as: UInt32.self)
        }
        try usb.bulkWrite(ep: SC.epReg, data: pkt, timeoutMs: 250)

        let deadline = Date().addingTimeInterval(timeout)
        roseCV.lock()
        while true {
            if lastRoseReg == reg, let v = roseShadow[reg] {
                roseCV.unlock()
                return v
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                roseCV.unlock()
                throw USBError.proto("RoseReg read 0x\(String(format: "%02X", reg)) timeout")
            }
            _ = roseCV.wait(until: Date().addingTimeInterval(min(remaining, 0.05)))
        }
    }

    private func regWriteUnlocked(_ reg: UInt8, _ value: UInt32) throws {
        var pkt = Data(count: 8)
        pkt.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(littleEndian: 0x8A01_0000 | UInt32(reg)), as: UInt32.self)
            raw.storeBytes(of: UInt32(littleEndian: value), toByteOffset: 4, as: UInt32.self)
        }
        try usb.bulkWrite(ep: SC.epReg, data: pkt, timeoutMs: 250)
    }

    func i2cWrite(dev: UInt8, data: [UInt8], stop: Bool = true, ddc: Bool = false) throws {
        guard (1 ... 16).contains(data.count) else {
            throw USBError.proto("I2C write length")
        }
        roseLock.lock()
        defer { roseLock.unlock() }
        for i in stride(from: 0, to: data.count, by: 4) {
            var word: UInt32 = 0
            for j in 0 ..< min(4, data.count - i) {
                word |= UInt32(data[i + j]) << (8 * (3 - j))
            }
            try regWriteUnlocked(UInt8(0x07 + i / 4), word)
        }
        let sts = try i2cRun(i2cTrigger(dev: dev & 0xFE, n: data.count, stop: stop, ddc: ddc))
        if (sts & (1 << 29)) != 0 {
            throw USBError.proto("I2C NACK 0x\(String(format: "%02X", dev)) sts=\(String(format: "%08X", sts))")
        }
        if (sts & 0xFF) != UInt32(data.count) {
            throw USBError.proto(
                "I2C wrote \(sts & 0xFF)/\(data.count) 0x\(String(format: "%02X", dev)) sts=\(String(format: "%08X", sts))"
            )
        }
    }

    func i2cRead(dev: UInt8, count: Int, ddc: Bool = false) throws -> [UInt8] {
        guard (1 ... 16).contains(count) else { throw USBError.proto("I2C read length") }
        roseLock.lock()
        defer { roseLock.unlock() }
        let sts = try i2cRun(i2cTrigger(dev: (dev & 0xFE) | 1, n: count, stop: true, ddc: ddc))
        if (sts & (1 << 29)) != 0 {
            throw USBError.proto("I2C NACK read 0x\(String(format: "%02X", dev)) sts=\(String(format: "%08X", sts))")
        }
        var out = [UInt8]()
        let words = (count + 3) / 4
        for i in 0 ..< words {
            let w = try regReadUnlocked(UInt8(0x0C + i), timeout: 0.30)
            out.append(UInt8((w >> 24) & 0xFF))
            out.append(UInt8((w >> 16) & 0xFF))
            out.append(UInt8((w >> 8) & 0xFF))
            out.append(UInt8(w & 0xFF))
        }
        return Array(out.prefix(count))
    }

    func siiRead(_ dev: UInt8, _ reg: UInt8, _ n: Int = 1) throws -> [UInt8] {
        // Match Python sii_read: pointer write (STOP=0) then read (RLock-nested).
        try i2cWrite(dev: dev, data: [reg], stop: false)
        return try i2cRead(dev: dev, count: n)
    }

    func siiRd(_ dev: UInt8, _ reg: UInt8) throws -> UInt8 {
        try siiRead(dev, reg, 1)[0]
    }

    func siiWr(_ dev: UInt8, _ reg: UInt8, _ val: UInt8) throws {
        try i2cWrite(dev: dev, data: [reg, val], stop: true)
    }

    // MARK: - Init / SiI HardwareInit

    func initDevice(shouldCancel: () -> Bool = { false }) throws {
        // Match Python init_device order (pipe reset → DE → evt → 0x04=7 → busTest).
        // Dirty restarts leave EP 0x84 AD-only; heal with soft recover → reopen →
        // at most ONE bus reset, then power-cycle message.
        busResetUsed = false
        DebugLog.line("initDevice: begin")
        try throwIfCancelled(shouldCancel)
        try bringUpTransport(stage: "primary", shouldCancel: shouldCancel)

        do {
            try seedAndBusTest(stage: "primary")
        } catch {
            try throwIfCancelled(shouldCancel)
            DebugLog.line("initDevice: bus test failed (\(error.localizedDescription)) — soft recover")
            try softRecoverRoseReg()
            do {
                try seedAndBusTest(stage: "soft-recover")
            } catch {
                try throwIfCancelled(shouldCancel)
                DebugLog.line("initDevice: soft recover failed \(evtStats()) — reopen once")
                try reopenAndBringUp(shouldCancel: shouldCancel)
                do {
                    try seedAndBusTest(stage: "reopen")
                } catch {
                    try throwIfCancelled(shouldCancel)
                    DebugLog.line("initDevice: reopen failed — single USB bus reset (budget)")
                    try usbResetAndBringUp(shouldCancel: shouldCancel)
                    do {
                        try seedAndBusTest(stage: "usb-reset")
                    } catch {
                        DebugLog.line("initDevice: RoseReg dead \(evtStats()) — need power cycle")
                        throw USBError.proto(
                            "RoseReg 응답 없음 (9B=0) — U6T 전원/USB 뽑았다가 다시 꽂기"
                        )
                    }
                }
            }
        }

        softStopVideoWrites()
        try? softRegWrite(0x1E, 0)
        usb.clearHalt(SC.epVideo)
        usb.clearHalt(SC.epAudio)
        try? startLogPump()
    }

    /// Stop FPGA streams + pumps so the next open doesn't inherit a live EP flood.
    /// Avoid bus reset here — it can wedge McCmd; initDevice self-heals with reopen/reset.
    func shutdownForRestart(resetUSB: Bool = false) {
        DebugLog.line("shutdown: begin resetUSB=\(resetUSB)")
        // Same order as the Windows driver's StopStream: MC_STOP_AUDIO (0x1E=0,
        // wait AdoSts bit30 clear) then MC_STOP_VIDEO (0x10=0x04000000 → 0).
        // Pumps keep draining EP 0x81/0x83 meanwhile so the FX3 DMA can flush;
        // EP 0x84 stays up until last because the stop polls need 9B replies.
        try? stopAudio()
        softStopVideoWrites()
        try? softRegWrite(0x1E, 0)
        usb.stopAudioPump()
        usb.stopVideoPump()
        stopBackground()
        DebugLog.line("shutdown: streams stopped, pumps cancelled")
        Thread.sleep(forTimeInterval: 0.05)
        for ep in SC.pipeResetOrder { usb.clearHalt(ep) }
        usb.clearHalt(SC.epReg)
        if resetUSB {
            do {
                try usb.reopen()
                DebugLog.line("shutdown: reopen OK")
            } catch {
                DebugLog.line("shutdown: reopen failed \(error.localizedDescription)")
            }
        }
    }

    private func resetEvtCounters() {
        roseCV.lock()
        roseShadow.removeAll()
        lastRoseReg = nil
        evtBytes = 0
        evt9B = 0
        evtAD = 0
        evtEv1 = 0
        roseCV.unlock()
    }

    private func bringUpTransport(stage: String, shouldCancel: () -> Bool = { false }) throws {
        try pingMcCmdOrReset(shouldCancel: shouldCancel)
        try throwIfCancelled(shouldCancel)
        _ = try mccmd([0x0B], expectReply: true)
        Thread.sleep(forTimeInterval: 0.35)
        try throwIfCancelled(shouldCancel)

        usb.clearHalt(SC.epLog)
        for ep in SC.pipeResetOrder {
            usb.clearHalt(ep)
            DebugLog.line(String(format: "initDevice[%@]: clearHalt 0x%02X", stage, ep))
        }
        Thread.sleep(forTimeInterval: 0.15)

        _ = try mccmd([0xDE, 0x01], expectReply: false)
        DebugLog.line("initDevice[\(stage)]: McCmd DE 01 sent")
        Thread.sleep(forTimeInterval: 0.2)
        try throwIfCancelled(shouldCancel)

        // Critical: EP 0x84 async pump BEFORE any RoseReg — never clearHalt while live.
        try startEvtPump()
        DebugLog.line("initDevice[\(stage)]: evt pump up, settling…")
        Thread.sleep(forTimeInterval: 0.6)
        try throwIfCancelled(shouldCancel)
        DebugLog.line("initDevice[\(stage)]: post-settle \(evtStats())")

        // Previous session left AD flood / no 9B → recover before first RoseReg write.
        if evt9B == 0, evtAD > 1_000 {
            DebugLog.line("initDevice[\(stage)]: AD-only flood (9B=0) — soft recover before bus test")
            try softRecoverRoseReg()
        }
    }

    private func seedAndBusTest(stage: String) throws {
        try softRegWrite(0x04, 7)
        try softRegWrite(0x26, 0)
        Thread.sleep(forTimeInterval: 0.05)
        try busTest()
        DebugLog.line("initDevice: bus test OK [\(stage)] \(evtStats())")
    }

    private func reopenAndBringUp(shouldCancel: () -> Bool = { false }) throws {
        stopBackground()
        bgStarted = false
        try usb.reopen()
        resetEvtCounters()
        try bringUpTransport(stage: "after-reopen", shouldCancel: shouldCancel)
    }

    private func usbResetAndBringUp(shouldCancel: () -> Bool = { false }) throws {
        guard !busResetUsed else {
            throw USBError.proto("McCmd/RoseReg 복구 실패 — U6T 전원/USB 뽑았다가 다시 꽂기")
        }
        busResetUsed = true
        stopBackground()
        bgStarted = false
        try usb.resetDevice()
        resetEvtCounters()
        try bringUpTransport(stage: "after-usb-reset", shouldCancel: shouldCancel)
    }

    /// McCmd 30 must return 0x23. Reopen once; bus reset only via `usbResetAndBringUp` budget.
    private func pingMcCmdOrReset(shouldCancel: () -> Bool = { false }) throws {
        usb.clearHalt(SC.epMcOut)
        usb.clearHalt(SC.epMcIn)

        func attemptPing() -> Data? {
            for attempt in 0 ..< 3 {
                if shouldCancel() { return nil }
                do {
                    let ping = try mccmd([0x30], expectReply: true)
                    if ping == Data([0x23]) { return ping }
                    DebugLog.line(
                        "initDevice: McCmd 30 attempt \(attempt + 1) bad reply "
                            + "\(ping?.map { String(format: "%02X", $0) }.joined() ?? "nil")"
                    )
                } catch {
                    DebugLog.line("initDevice: McCmd 30 attempt \(attempt + 1) \(error.localizedDescription)")
                }
                for _ in 0 ..< 4 {
                    do { _ = try usb.bulkRead(ep: SC.epMcIn, maxLength: 64, timeoutMs: 5) }
                    catch { break }
                }
                usb.clearHalt(SC.epMcOut)
                usb.clearHalt(SC.epMcIn)
                Thread.sleep(forTimeInterval: 0.1)
            }
            return nil
        }

        if attemptPing() == Data([0x23]) { return }
        try throwIfCancelled(shouldCancel)

        DebugLog.line("initDevice: McCmd wedged — reopen once")
        do {
            try usb.reopen()
            usb.clearHalt(SC.epMcOut)
            usb.clearHalt(SC.epMcIn)
            if attemptPing() == Data([0x23]) { return }
        } catch {
            DebugLog.line("initDevice: reopen for McCmd failed \(error.localizedDescription)")
        }
        try throwIfCancelled(shouldCancel)

        // Shared 1× bus-reset budget with RoseReg recovery.
        if !busResetUsed {
            busResetUsed = true
            DebugLog.line("initDevice: McCmd still down — using single USB reset budget")
            try usb.resetDevice()
            usb.clearHalt(SC.epMcOut)
            usb.clearHalt(SC.epMcIn)
            if attemptPing() == Data([0x23]) { return }
            Thread.sleep(forTimeInterval: 0.5)
            if attemptPing() == Data([0x23]) { return }
        }
        throw USBError.proto("McCmd 30 실패 — U6T 전원/USB 뽑았다가 다시 꽂기")
    }

    /// MC_STOP_VIDEO write-only. Does not touch EP 0x84.
    func softStopVideoWrites(bits: Int = 16) {
        DebugLog.line("quiesce: soft-stop video (write-only, no evt halt)")
        let bit22: UInt32 = (bits == 24 || bits == 32) ? (1 << 22) : 0
        try? softRegWrite(0x10, 0x0400_0000 | bit22)
        Thread.sleep(forTimeInterval: 0.05)
        try? softRegWrite(0x10, 0)
        Thread.sleep(forTimeInterval: 0.05)
    }

    /// RoseReg write that does not need EP 0x84 replies.
    private func softRegWrite(_ reg: UInt8, _ value: UInt32) throws {
        var pkt = Data(count: 8)
        pkt.withUnsafeMutableBytes { raw in
            raw.storeBytes(of: UInt32(littleEndian: 0x8A01_0000 | UInt32(reg)), as: UInt32.self)
            raw.storeBytes(of: UInt32(littleEndian: value), toByteOffset: 4, as: UInt32.self)
        }
        try usb.bulkWrite(ep: SC.epReg, data: pkt, timeoutMs: 250)
    }

    private func busTest() throws {
        // Minimal probe first (Python often only checks AA550000).
        try softRegWrite(0x07, 0xAA55_0000)
        let got = try regRead(0x07, timeout: 1.0)
        guard got == 0xAA55_0000 else {
            throw USBError.proto(String(format: "bus test fail wrote AA550000 got %08X", got))
        }
        // Extra patterns when the pipe is healthy.
        for pat: UInt32 in [0x55AA_00FF, 0] {
            try softRegWrite(0x07, pat)
            let v = try regRead(0x07, timeout: 0.50)
            if v != pat {
                throw USBError.proto(String(format: "bus test fail wrote %08X got %08X", pat, v))
            }
        }
    }

    /// Cancel evt URBs first, then halt/DE/restart — never halt 0x84 under live URBs.
    private func softRecoverRoseReg() throws {
        DebugLog.line("recover: begin \(evtStats())")
        // No RoseReg writes here — 0x10 before 0x04=7 is what wedged 9B.
        usb.stopEvtPump()
        bgStarted = false
        Thread.sleep(forTimeInterval: 0.2)
        for ep in SC.pipeResetOrder { usb.clearHalt(ep) }
        usb.clearHalt(SC.epReg)
        Thread.sleep(forTimeInterval: 0.15)
        _ = try mccmd([0xDE, 0x01], expectReply: false)
        Thread.sleep(forTimeInterval: 0.25)
        try startEvtPump()
        Thread.sleep(forTimeInterval: 0.6)
        roseCV.lock()
        roseShadow.removeAll()
        lastRoseReg = nil
        evtBytes = 0
        evt9B = 0
        evtAD = 0
        evtEv1 = 0
        roseCV.unlock()
        DebugLog.line("recover: ready \(evtStats())")
    }

    func siiHardwareInit() throws {
        try siiWr(SC.sii0, 0x05, 0x10)
        let seq: [(UInt8, UInt8, UInt8)] = [
            (SC.sii1, 0x18, 0x54), (SC.sii1, 0x13, 0x0F), (SC.sii1, 0x14, 0x20),
            (SC.sii1, 0x15, 0x00), (SC.sii1, 0x16, 0x00), (SC.sii1, 0x38, 0x0C),
            (SC.sii0, 0x79, 0x06), (SC.sii1, 0x37, 0x03), (SC.sii0, 0x81, 0x20),
            (SC.sii0, 0x88, 0x9A), (SC.sii0, 0x89, 0x36),
            (SC.sii0, 0xB6, 0xC1), (SC.sii0, 0xB7, 0x87), (SC.sii0, 0xB8, 0x01),
            (SC.sii0, 0xBB, 0x01), (SC.sii0, 0x75, 0xF6), (SC.sii0, 0x76, 0x88),
            (SC.sii0, 0x77, 0x44), (SC.sii0, 0x78, 0x43), (SC.sii0, 0x7D, 0x18),
            (SC.sii0, 0x7E, 0x00), (SC.sii0, 0x7A, 0x20), (SC.sii0, 0xBC, 0x03),
            (SC.sii0, 0xBB, 0x01),
        ]
        for (d, r, v) in seq { try siiWr(d, r, v) }
        _ = try siiRd(SC.sii1, 0x34)
        // SetAudioFormat (driver): clear B5 bit2 then bit0, THEN ACR/I2S table.
        try siiRMW(SC.sii0, 0xB5, andMask: 0xFB, orMask: 0)
        try siiRMW(SC.sii0, 0xB5, andMask: 0xFE, orMask: 0)
        try siiWr(SC.sii1, 0x27, 0xFC)
        try siiWr(SC.sii1, 0x29, 0x16)
        try siiWr(SC.sii1, 0x26, 0x40)
        try siiWr(SC.sii1, 0x02, 0x52)
        try siiRMW(SC.sii0, 0xB5, andMask: 0xFF, orMask: 0x01)
        // SetActiveAudio(0) during bring-up; mutes on until program/arm.
        try siiRMW(SC.sii1, 0x3F, andMask: 0x7F, orMask: 0x20)
        try siiRMW(SC.sii1, 0x37, andMask: 0xFF, orMask: 0x01) // VideoMute
        try siiRMW(SC.sii1, 0x37, andMask: 0xFF, orMask: 0x02) // AudioMute
        try siiRMW(SC.sii1, 0x29, andMask: 0xFB, orMask: 0)
        try siiWr(SC.sii1, 0x00, 0x81)
        try siiRMW(SC.sii0, 0x05, andMask: 0xFF, orMask: 0x40)
        try siiWr(SC.sii0, 0x07, 0x00)
        try siiRMW(SC.sii0, 0x78, andMask: 0xFF, orMask: 0x01)
        try siiWr(SC.sii0, 0x09, 0x91)
        let mis = try regRead(0x26)
        try regWrite(0x26, mis & ~UInt32(1 << 4))
    }

    private func siiRMW(_ dev: UInt8, _ reg: UInt8, andMask: UInt8, orMask: UInt8) throws {
        let v = try siiRd(dev, reg)
        try siiWr(dev, reg, (v & andMask) | orMask)
    }

    func waitSignal(seconds: TimeInterval, shouldCancel: () -> Bool = { false }) throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            try throwIfCancelled(shouldCancel)
            let st = try siiRd(SC.sii0, 0x06)
            if (st & 3) == 3 { return true }
            Thread.sleep(forTimeInterval: 0.15)
        }
        return false
    }

    struct FrameRegs {
        var geometry: VideoGeometry
        var width: Int { geometry.width }
        var lines: Int { geometry.height }
        var stride: Int { geometry.stride }
        var hbegin: Int { geometry.hbegin }
        var vbegin: Int { geometry.vbegin }
        var reg13: UInt32 { geometry.reg13 }
        var reg14: UInt32 { geometry.reg14 }
    }

    /// SiI output setup + Opus `frame_regs` → FPGA 0x13/0x14.
    func programVideo(resolution: CaptureResolution = .auto) throws -> FrameRegs {
        let mute = try siiRd(SC.sii1, 0x37)
        try siiWr(SC.sii1, 0x37, mute & 0xFC)
        let vs = try siiRd(SC.sii0, 0x55)
        let v48 = UInt8((((Int(vs) << 6) & 0xFF) ^ 0xC0) | 5)
        try siiWr(SC.sii0, 0x48, v48)
        try siiWr(SC.sii0, 0x4A, 0x9A)
        try siiWr(SC.sii0, 0x49, 0x03)
        try siiWr(SC.sii0, 0x08, 0x05)
        Thread.sleep(forTimeInterval: 0.12)

        let de = try siiRead(SC.sii0, 0x4E, 2)
        let dl = try siiRead(SC.sii0, 0x50, 2)
        let depix = Int(de[0]) | Int(de[1]) << 8
        let delines = (Int(dl[0]) | Int(dl[1]) << 8) & ~1

        let hv = try siiRead(SC.sii0, 0x3A, 4)
        let hfpB = try siiRead(SC.sii0, 0x59, 2)
        let hsyB = try siiRead(SC.sii0, 0x5B, 2)
        let vb = Int(try siiRd(SC.sii0, 0x52))
        let htot = Int(hv[0]) | Int(hv[1]) << 8
        let hfp = Int(hfpB[0]) | Int(hfpB[1]) << 8
        let hsy = Int(hsyB[0]) | Int(hsyB[1]) << 8
        var hb = htot - hsy - hfp - depix
        if !(16 ... 400).contains(hb) { hb = 148 }
        let rep = ((try siiRd(SC.sii1, 0x48)) & 3) != 0
        let interlaced = ((try siiRd(SC.sii0, 0x55)) & 4) != 0

        let geo = try VideoFormatBuilder.geometry(
            depix: depix,
            delines: delines,
            hbegin: hb,
            vbegin: vb,
            pixelRepeat: rep,
            interlaced: interlaced
        )
        if let forced = resolution.forcedSize {
            guard VideoFormatBuilder.matches(geo, forced: forced) else {
                throw USBError.proto(
                    "HDMI \(geo.label) ≠ 선택 \(forced.w)×\(forced.h) — Auto 또는 소스 해상도 맞추기"
                )
            }
        }

        DebugLog.line(
            "programVideo: DE=\(depix)x\(delines) HV=\(htot)x\(Int(hv[2]) | Int(hv[3]) << 8) "
                + "→ \(geo.label) stride=\(geo.stride) hb=\(geo.hbegin) vb=\(geo.vbegin) "
                + "pair=\(geo.linePairBytes) reg13=\(String(format: "%08X", geo.reg13)) "
                + "reg14=\(String(format: "%08X", geo.reg14))"
        )

        try siiWr(SC.sii1, 0x37, 0x00)
        let r5 = try siiRd(SC.sii0, 0x05)
        try siiWr(SC.sii0, 0x05, r5 | 2)
        Thread.sleep(forTimeInterval: 0.01)
        try siiWr(SC.sii0, 0x05, r5 & ~2)
        try regWrite(0x13, geo.reg13)
        try regWrite(0x14, geo.reg14)
        return FrameRegs(geometry: geo)
    }

    /// Back-compat for smoke.
    func program1080p() throws -> FrameRegs {
        try programVideo(resolution: .p1080)
    }

    /// FPGA VdoSts: signal_valid when (v & 0x60000) == 0x60000; running uses bit30/31.
    func vdoSignalValid(_ v: UInt32) -> Bool { (v & 0x60000) == 0x60000 }

    /// Arm EP 0x81 for YUY2:
    /// 1) `0x84000000` — official YUV start (bit26 frame sync), solid wait (no RoseReg spam)
    /// 2) if still 0 bytes → `0x80000000` flood (live quirk)
    /// 3) re-assert `0x84000000` so SYNC_MAGIC tags keep inserting while streaming
    func armVideo(
        frame: FrameRegs? = nil,
        bits: Int = 16,
        bytesSoFar: () -> Int = { 0 },
        shouldCancel: () -> Bool = { false }
    ) throws {
        try throwIfCancelled(shouldCancel)
        if let frame {
            try regWrite(0x13, frame.reg13)
            try regWrite(0x14, frame.reg14)
        }
        let pre = try regRead(0x1A, timeout: 0.10)
        DebugLog.line(String(format: "armVideo: pre 0x1A=%08X signal_valid=%@", pre, "\(vdoSignalValid(pre))"))
        try regWrite(0x11, 0)
        try regWrite(0x12, 0x0048_0000)

        let bit22: UInt32 = (bits == 24 || bits == 32) ? (1 << 22) : 0
        let official: UInt32 = 0x8400_0000 | bit22
        let flood: UInt32 = 0x8000_0000 | bit22

        let b0 = bytesSoFar()
        // Always prime bit26, then flood. Official alone can spit a burst and stall.
        try regWrite(0x10, official)
        DebugLog.line(String(format: "armVideo: ctrl=%08X (prime)", official))
        Thread.sleep(forTimeInterval: 0.15)
        try throwIfCancelled(shouldCancel)
        DebugLog.line(String(format: "armVideo: prime delta=%d", bytesSoFar() - b0))

        let b1 = bytesSoFar()
        try regWrite(0x10, flood)
        DebugLog.line(String(format: "armVideo: ctrl=%08X (flood)", flood))
        Thread.sleep(forTimeInterval: 0.30)
        try throwIfCancelled(shouldCancel)
        let d1 = bytesSoFar() - b1
        let v = (try? regRead(0x1A, timeout: 0.05)) ?? 0
        DebugLog.line(String(format: "armVideo: flood delta=%d 0x1A=%08X total=%d", d1, v, bytesSoFar() - b0))
        guard d1 > 0 else {
            throw USBError.proto("EP 0x81 no data after arm — HDMI/FPGA signal_valid 확인")
        }
    }

    /// Opus `video_stop` / MC_STOP_VIDEO 0x3B.
    func stopVideo(bits: Int = 16) throws {
        softStopVideoWrites(bits: bits)
        // regRead() floors its timeout at 0.8 s — bound the whole poll, and give up
        // on the first failed read (dead 9B path) instead of 50 × 0.8 s = 40 s.
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            guard let v = try? regRead(0x1A, timeout: 0.05) else { break }
            if (v & (3 << 30)) == 0 { break }
            Thread.sleep(forTimeInterval: 0.002)
        }
        Thread.sleep(forTimeInterval: 0.05)
        usb.clearHalt(SC.epVideo)
    }

    // MARK: - Audio (EP 0x83 / MC_START_AUDIO 0x3C)

    /// Driver `0x17770` — AdoSts 0x22 low 12 bits → sample rate.
    static func sampleRate(fromAdoSts a: UInt32) -> Int {
        let cnt = Int(a & 0xFFF)
        if cnt >= 0x3AC { return 96_000 }
        if cnt >= 0x370 { return 88_200 }
        if cnt >= 0x1CC { return 48_000 }
        if cnt >= 0x1A4 { return 44_100 }
        if cnt >= 0x12C { return 32_000 }
        return 48_000
    }

    /// McCmd 55/53: MIS_SEL bit1 — HDMI=0, LINE(analog)=1.
    func selectAudioInput(_ source: AudioInputSource) throws {
        let mis = try regRead(0x26)
        let next: UInt32 = source.misBit1
            ? (mis | UInt32(1 << 1))
            : (mis & ~UInt32(1 << 1))
        try regWrite(0x26, next)
        DebugLog.line(String(
            format: "audio: input %@ → 0x26=%08X (bit1=%d)",
            source.rawValue, next, source.misBit1 ? 1 : 0
        ))
    }

    func selectHdmiAudioInput() throws {
        try selectAudioInput(.hdmi)
    }

    /// Audio packet size the FPGA should emit per bulk transfer on EP 0x83.
    ///
    /// From `IStreamManager::AudioPipeThread` (SCastRU6 @ 0x19c84..0x19d62):
    ///   size = (rate == 44100) ? 0x6E4 : 0x780      // 1764 / 1920 bytes
    ///   HW_StartStream(1, STREAM_TYPE_AUDIO, 0, size >> 8, size & 0xFF, 8)
    /// i.e. p1:p2 is a big-endian byte count = 10 ms of S16LE stereo
    /// (480 frames × 4 B @ 48 kHz, 441 × 4 B @ 44.1 kHz).
    /// With p1=p2=0 the FPGA flushes every 16 bytes → ~48k tiny URBs/s, which the
    /// host cannot keep up with (that was the garbled / dropping audio).
    static func audioPacketBytes(rate: Int) -> Int {
        rate == 44_100 ? 0x6E4 : 0x780
    }

    /// SiI9135 HDMI audio output enable.
    ///
    /// HardwareInit already ran the driver's SetAudioFormat (68:27=FC, 29=16, 26=40,
    /// 02=52) and left audio muted. Here, mirroring the driver:
    ///   AudioMute(0) @0x15c1c: 68:37 &= ~0x02 ; 68:29 |= 0x04   (+ VideoMute(0): 37 bit0)
    ///   Chip_Audio_EnableDataOut(1) → SetActiveAudio(1) @0x162a8: 68:3F |= 0x80|0x20
    ///   ResetFIFO @0x15ba8 (driver does it on every 60:74 under/overflow interrupt)
    /// One deliberate difference — AEC off (60:B5 bit0 = 0):
    ///   with AEC on, the SiI auto-mutes itself again right after unmute on this board
    ///   (68:37 reads back 02) and while muted its I2S output stops clocking, so the
    ///   FPGA keeps re-sending one frozen sample. Verified 2026-12-06: AEC off →
    ///   real, continuous PCM; AEC on → constant value. The driver services that via
    ///   its interrupt thread, which we don't have (no I2C allowed on the drain path).
    func enableSiiAudioOut(shouldCancel: () -> Bool = { false }) throws {
        try throwIfCancelled(shouldCancel)
        let link = (try? siiRd(SC.sii1, 0x34)) ?? 0
        let aif = (try? siiRead(SC.sii1, 0x80, 5)) ?? []
        let aifHex = aif.map { String(format: "%02X", $0) }.joined(separator: " ")
        var n: UInt32 = 0, cts: UInt32 = 0
        if let nb = try? siiRead(SC.sii1, 0x06, 3) {
            n = UInt32(nb[0]) | UInt32(nb[1]) << 8 | UInt32(nb[2]) << 16
        }
        if let cb = try? siiRead(SC.sii1, 0x0C, 3) {
            cts = UInt32(cb[0]) | UInt32(cb[1]) << 8 | UInt32(cb[2]) << 16
        }
        DebugLog.line(String(
            format: "audio: HDMI link34=%02X AIF[%@] N=%06X CTS=%06X",
            link, aifHex.isEmpty ? "-" : aifHex, n, cts
        ))

        let aec = try siiRd(SC.sii0, 0xB5)
        try siiWr(SC.sii0, 0xB5, aec & ~0x01) // AEC off — see doc comment
        let m = try siiRd(SC.sii1, 0x37)
        try siiWr(SC.sii1, 0x37, m & ~0x03)
        let a = try siiRd(SC.sii1, 0x29)
        try siiWr(SC.sii1, 0x29, a | 0x04)
        let f = try siiRd(SC.sii1, 0x3F)
        try siiWr(SC.sii1, 0x3F, f | 0xA0)
        // Bring-up experiments: SC_SII_POKE="68:27=FD,60:08=05" (applied before FIFO reset)
        if let env = ProcessInfo.processInfo.environment["SC_SII_POKE"] {
            for kv in env.split(separator: ",") {
                let p = kv.split(whereSeparator: { $0 == ":" || $0 == "=" })
                guard p.count == 3, let d = UInt8(p[0], radix: 16), let r = UInt8(p[1], radix: 16),
                      let v = UInt8(p[2], radix: 16) else { continue }
                try siiWr(d, r, v)
                DebugLog.line(String(format: "audio: POKE %02X:%02X=%02X", d, r, v))
            }
        }
        try throwIfCancelled(shouldCancel)
        let st = try siiTakeAudioFifoStatus()
        try siiResetAudioFifo()
        let m2 = (try? siiRd(SC.sii1, 0x37)) ?? 0xFF
        DebugLog.line(String(
            format: "audio: SiI enable B5:%02X→%02X 37:%02X→%02X(now %02X) 29:%02X→%02X 3F:%02X→%02X fifo74=%02X",
            aec, aec & ~0x01, m, m & ~0x03, m2, a, a | 0x04, f, f | 0xA0, st
        ))
        if (m2 & 0x02) != 0 {
            DebugLog.line("audio: WARN SiI re-muted (68:37 bit1) — HDMI audio will be frozen")
        }
    }

    /// SiI9135 interrupt status 4 (60:74): bit0 = audio FIFO underflow, bit1 = overflow.
    /// Returns the sticky value and clears it (W1C), like the driver ISR @0x1537a.
    func siiTakeAudioFifoStatus() throws -> UInt8 {
        let st = try siiRd(SC.sii0, 0x74)
        if st != 0 { try siiWr(SC.sii0, 0x74, st) }
        return st
    }

    /// CHdmiCtrl_SII9135::ResetFIFO (@0x15ba8): 60:05 |= 0x02, 10 ms, clear.
    /// The driver calls this on every FIFO under/overflow interrupt; without it the
    /// SiI keeps re-sending one stale sample (frozen-value "audio").
    func siiResetAudioFifo() throws {
        let r5 = try siiRd(SC.sii0, 0x05)
        try siiWr(SC.sii0, 0x05, r5 | 0x02)
        Thread.sleep(forTimeInterval: 0.01)
        try siiWr(SC.sii0, 0x05, r5 & ~0x02)
    }

    /// MC_START_AUDIO (`3C p1 p2 p3`).
    /// HW_StartStream copies caller stack args → p1/p2/p3; interpreter only uses
    /// p1/p2 for `0x1E = 0x80000000|(p1<<8)|p2` (p3 unused, driver passes 8).
    /// p1/p2 = nil → derive from the AdoSts rate like the Windows driver.
    @discardableResult
    func armAudio(
        input: AudioInputSource = .hdmi,
        p1 explicitP1: UInt8? = nil,
        p2 explicitP2: UInt8? = nil,
        configureSii: Bool = true,
        bytesSoFar: () -> Int = { 0 },
        shouldCancel: () -> Bool = { false }
    ) throws -> (rate: Int, sts: UInt32) {
        try throwIfCancelled(shouldCancel)
        try selectAudioInput(input)
        // SiI path only matters for HDMI digital; LINE is FPGA ADC/analog mux.
        // Callers may run enableSiiAudioOut() before the video pump to avoid ring overflow.
        if configureSii {
            if input == .hdmi {
                try enableSiiAudioOut(shouldCancel: shouldCancel)
            } else {
                DebugLog.line("audio: LINE selected — skip SiI digital unmute")
            }
        }

        try throwIfCancelled(shouldCancel)
        // Clear any stale run bit, then program buffer windows + start.
        try? softRegWrite(0x1E, 0)
        Thread.sleep(forTimeInterval: 0.02)
        try throwIfCancelled(shouldCancel)

        let preSts = (try? regRead(0x22, timeout: 0.05)) ?? 0
        let preRate = Self.sampleRate(fromAdoSts: preSts)
        let pktBytes = Self.audioPacketBytes(rate: preRate)
        let p1 = explicitP1 ?? UInt8((pktBytes >> 8) & 0xFF)
        let p2 = explicitP2 ?? UInt8(pktBytes & 0xFF)
        DebugLog.line(String(
            format: "armAudio: pre 0x22=%08X rate≈%d → packet %d B (p1=%02X p2=%02X)",
            preSts, preRate, (Int(p1) << 8) | Int(p2), p1, p2
        ))

        try regWrite(0x1F, 0x0090_0000)
        try regWrite(0x20, 0x0098_0000)
        let ctrl: UInt32 = 0x8000_0000 | UInt32(p1) << 8 | UInt32(p2)
        try regWrite(0x1E, ctrl)

        let rb1e = (try? regRead(0x1E, timeout: 0.05)) ?? 0
        let rb1f = (try? regRead(0x1F, timeout: 0.05)) ?? 0
        let rb20 = (try? regRead(0x20, timeout: 0.05)) ?? 0
        DebugLog.line(String(
            format: "armAudio: ctrl=%08X readback 1E=%08X 1F=%08X 20=%08X",
            ctrl, rb1e, rb1f, rb20
        ))

        // AdoSts (0x22) bit30 alone is not proof of flow: on some starts the FPGA
        // reports 0x400001DF (bit30, no bit31) and EP 0x83 stays silent forever.
        // Working starts go 0x800001DF → (re-write 0x1E) → 0xC00001DF + data.
        // Ground truth = bytes on EP 0x83, so verify and re-kick up to 3×.
        var sts: UInt32 = 0
        var delta = 0
        for attempt in 0 ..< 4 {
            try throwIfCancelled(shouldCancel)
            if attempt > 0 {
                DebugLog.line(String(
                    format: "armAudio: no EP 0x83 data (0x22=%08X) — re-kick %d", sts, attempt
                ))
                try? softRegWrite(0x1E, 0)
                Thread.sleep(forTimeInterval: 0.03)
                try regWrite(0x1E, ctrl)
            }
            let b0 = bytesSoFar()
            for i in 0 ..< 100 {
                try throwIfCancelled(shouldCancel)
                sts = (try? regRead(0x22, timeout: 0.05)) ?? 0
                if (sts & 0xC000_0000) == 0xC000_0000 { break }
                // Re-assert 0x1E once if still not fully running after ~20 polls.
                if i == 20 {
                    DebugLog.line(String(format: "armAudio: retry 0x1E (0x22=%08X)", sts))
                    try? regWrite(0x1E, ctrl)
                }
                Thread.sleep(forTimeInterval: 0.001)
            }
            // 1920 B arrive every 10 ms — 150 ms is plenty to see several.
            let flowDeadline = Date().addingTimeInterval(0.15)
            while Date() < flowDeadline, bytesSoFar() - b0 == 0 {
                Thread.sleep(forTimeInterval: 0.01)
            }
            delta = bytesSoFar() - b0
            if delta > 0 { break }
        }
        Thread.sleep(forTimeInterval: 0.05)
        try throwIfCancelled(shouldCancel)
        let rate = Self.sampleRate(fromAdoSts: sts)
        DebugLog.line(String(
            format: "armAudio: 0x22=%08X running=%d rate≈%d delta=%d%@",
            sts, (sts >> 30) & 1, rate, delta, delta == 0 ? " (NO DATA)" : ""
        ))
        return (rate, sts)
    }

    func stopAudio() throws {
        try? softRegWrite(0x1E, 0)
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            guard let v = try? regRead(0x22, timeout: 0.05) else { break }
            if (v & (1 << 30)) == 0 { break }
            Thread.sleep(forTimeInterval: 0.002)
        }
        Thread.sleep(forTimeInterval: 0.05)
        usb.clearHalt(SC.epAudio)
    }
}

private extension Data {
    var hexDump: String {
        map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
