import Foundation

/// Headless EP 0x83 diagnostics:
///   SuperCastViewer --audio-probe [--input hdmi|line] [--pkt 0780] [--secs 4]
/// Brings the device up like CaptureSession (video armed + drained, then audio),
/// records URB size histogram / byte rate / raw dump, then shuts down cleanly.
enum AudioProbe {
    static func run(_ args: [String]) -> Int {
        func log(_ s: String) {
            DebugLog.line("probe: \(s)")
        }
        func arg(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        let input: AudioInputSource = (arg("--input") == "line") ? .line : .hdmi
        let secs = Double(arg("--secs") ?? "4") ?? 4
        var p1: UInt8?
        var p2: UInt8?
        if let pkt = arg("--pkt"), let v = UInt16(pkt, radix: 16) {
            p1 = UInt8(v >> 8)
            p2 = UInt8(v & 0xFF)
        }

        var usb: LibUSBDevice?
        var proto: SuperCastProtocol?
        defer {
            proto?.shutdownForRestart(resetUSB: false)
            usb?.close()
            log("closed")
        }
        do {
            let dev = try LibUSBDevice()
            usb = dev
            let p = SuperCastProtocol(usb: dev)
            proto = p
            try p.initDevice()
            try p.siiHardwareInit()
            guard try p.waitSignal(seconds: 8) else { throw USBError.proto("no HDMI signal") }
            let fr = try p.programVideo(resolution: .auto)
            try? p.stopVideo()
            try? p.stopAudio()
            dev.clearHalt(SC.epVideo)
            dev.clearHalt(SC.epAudio)
            dev.stopLogPump()

            let vBytes = VideoByteCounter()
            let aBytes = VideoByteCounter()
            let histLock = NSLock()
            var hist: [Int: Int] = [:]
            var urbs = 0
            var dump = Data()
            dump.reserveCapacity(2 << 20)

            try dev.startVideoPump(rawHandler: { _, len in vBytes.add(len) })
            try dev.startAudioPump(rawHandler: { ptr, len in
                aBytes.add(len)
                histLock.lock()
                hist[len, default: 0] += 1
                urbs += 1
                if dump.count < (2 << 20) { dump.append(ptr, count: len) }
                histLock.unlock()
            })
            Thread.sleep(forTimeInterval: 0.05)
            try p.armVideo(frame: fr, bytesSoFar: { vBytes.value })
            try p.selectAudioInput(input)
            if input == .hdmi {
                try p.enableSiiAudioOut()
                var dumpRegs: [String] = []
                for (d, r) in [(SC.sii0, UInt8(0x05)), (SC.sii0, 0x07), (SC.sii0, 0x08), (SC.sii0, 0x09),
                               (SC.sii0, 0x3C), (SC.sii0, 0x3D), (SC.sii0, 0x3E), (SC.sii0, 0x3F),
                               (SC.sii0, 0xB5), (SC.sii1, 0x02), (SC.sii1, 0x15), (SC.sii1, 0x26),
                               (SC.sii1, 0x27), (SC.sii1, 0x28), (SC.sii1, 0x29), (SC.sii1, 0x2A),
                               (SC.sii1, 0x37), (SC.sii1, 0x3E), (SC.sii1, 0x3F)] {
                    let v = (try? p.siiRd(d, r)).map { String(format: "%02X", $0) } ?? "--"
                    dumpRegs.append(String(format: "%02X:%02X=", d, r) + v)
                }
                log("SiI regs " + dumpRegs.joined(separator: " "))
            }
            let arm = try p.armAudio(input: input, p1: p1, p2: p2, configureSii: false,
                                     bytesSoFar: { aBytes.value })
            if input == .hdmi {
                let st74 = (try? p.siiTakeAudioFifoStatus()) ?? 0xFF
                log(String(format: "SiI 60:74 after arm = %02X (bit0 under, bit1 over)", st74))
                if !args.contains("--no-fifo-reset") {
                    try p.siiResetAudioFifo()
                    log("SiI ResetFIFO done")
                }
            }
            histLock.lock(); hist.removeAll(); urbs = 0; dump.removeAll(keepingCapacity: true); histLock.unlock()
            let a0 = aBytes.value
            let v0 = vBytes.value
            let t0 = Date()
            if input == .hdmi {
                // Sample SiI mute / exception state while streaming.
                let steps = 4
                for k in 0 ..< steps {
                    Thread.sleep(forTimeInterval: secs / Double(steps))
                    let m37 = (try? p.siiRd(SC.sii1, 0x37)) ?? 0xFF
                    let s71 = (try? p.siiRd(SC.sii0, 0x71)) ?? 0xFF
                    let s72 = (try? p.siiRd(SC.sii0, 0x72)) ?? 0xFF
                    let s73 = (try? p.siiRd(SC.sii0, 0x73)) ?? 0xFF
                    let s74 = (try? p.siiRd(SC.sii0, 0x74)) ?? 0xFF
                    let s7b = (try? p.siiRd(SC.sii0, 0x7B)) ?? 0xFF
                    let s7c = (try? p.siiRd(SC.sii0, 0x7C)) ?? 0xFF
                    let ab5 = (try? p.siiRd(SC.sii0, 0xB5)) ?? 0xFF
                    log(String(format: "t%d 68:37=%02X intr 71=%02X 72=%02X 73=%02X 74=%02X 7B=%02X 7C=%02X B5=%02X",
                               k, m37, s71, s72, s73, s74, s7b, s7c, ab5))
                }
            } else {
                Thread.sleep(forTimeInterval: secs)
            }
            if input == .hdmi {
                let st74 = (try? p.siiTakeAudioFifoStatus()) ?? 0xFF
                log(String(format: "SiI 60:74 at end = %02X", st74))
            }
            let dt = Date().timeIntervalSince(t0)
            let aRate = Double(aBytes.value - a0) / dt
            let vRate = Double(vBytes.value - v0) / dt
            histLock.lock()
            let top = hist.sorted { $0.value > $1.value }.prefix(8)
                .map { "\($0.key):\($0.value)" }.joined(separator: ",")
            let n = urbs
            let raw = dump
            histLock.unlock()
            var pk = 0, nz = 0
            raw.withUnsafeBytes { b in
                let s16 = b.bindMemory(to: Int16.self)
                for v in s16 { let a = abs(Int(Int16(littleEndian: v))); if a > pk { pk = a }; if a > 64 { nz += 1 } }
            }
            log("LEVEL peak=\(pk) nonzero(>64)=\(raw.count > 1 ? nz * 100 / (raw.count / 2) : 0)%")
            let path = "/tmp/supercast-audio-probe.raw"
            FileManager.default.createFile(atPath: path, contents: raw)
            log(String(
                format: "RESULT rate=%d audio=%.1f KB/s (%.0f URB/s) video=%.1f MB/s urbHist[%@] dump=%d B → %@",
                arm.rate, aRate / 1000, Double(n) / dt, vRate / 1e6, top, raw.count, path
            ))
            return 0
        } catch {
            log("FAIL \(error.localizedDescription)")
            return 1
        }
    }
}
