import Foundation

/// UI-independent U6T capture pipeline, shared by the SwiftUI viewer
/// (`CaptureSession`) and the OBS source plugin (`OBSPlugin/`).
///
/// `run()` blocks the calling thread: open → InitDevice → SiI → program video →
/// arm video → SiI audio → arm audio → drain loop → clean teardown (streams
/// stopped, URBs cancelled, USB closed). It always tears down, also on throw.
final class CaptureEngine: @unchecked Sendable {
    struct Config: Sendable {
        var resolution: CaptureResolution = .auto
        var audioInput: AudioInputSource = .hdmi
        /// Throw if no complete frame arrives for this long while streaming
        /// (source changed mode / cable pulled). nil = never.
        var noFrameTimeout: TimeInterval?
    }

    struct Stats: Sendable {
        var videoMBps: Double
        var audioKBps: Double
        var frames: Int
        var syncHits: Int
        var mismatch: Int
        var broken: Int
    }

    struct Callbacks {
        /// Human-readable phase ("InitDevice…", "arm video…").
        var status: (String) -> Void = { _ in }
        /// Geometry is known (before any frame).
        var geometry: (VideoGeometry) -> Void = { _ in }
        /// Audio sample rate (may be called twice: guess, then measured).
        var audioRate: (Int) -> Void = { _ in }
        /// Streaming started.
        var streaming: () -> Void = {}
        /// One complete YUY2 frame, `width*2` bytes per line. Called on the drain thread;
        /// the buffer is only valid during the call. `sequence` counts source frames
        /// (SYNC markers), so a jump > 1 means frames were lost on the way.
        var video: (UnsafeRawBufferPointer, _ width: Int, _ height: Int, _ sequence: Int) -> Void = { _, _, _, _ in }
        /// One EP 0x83 transfer of S16LE stereo. Called on the libusb event thread.
        var audio: (UnsafePointer<UInt8>, _ length: Int) -> Void = { _, _ in }
        /// Every 0.5 s on the drain thread.
        var stats: (Stats) -> Void = { _ in }
    }

    let config: Config
    private let cb: Callbacks

    init(config: Config, callbacks: Callbacks) {
        self.config = config
        cb = callbacks
    }

    func run(stop stopBox: StopBox) throws {
        let cancel = { stopBox.value }
        var usb: LibUSBDevice?
        var proto: SuperCastProtocol?
        defer {
            proto?.shutdownForRestart(resetUSB: false)
            usb?.close()
        }

        let device = try LibUSBDevice()
        usb = device
        let p = SuperCastProtocol(usb: device)
        proto = p

        DebugLog.line(
            "capture: Start build=2026-12-06g resolution=\(config.resolution.rawValue) "
                + "audio=\(config.audioInput.rawValue)"
        )
        cb.status("InitDevice…")
        try p.initDevice(shouldCancel: cancel)
        try checkStop(stopBox)
        cb.status("SiI9135 init…")
        try p.siiHardwareInit()
        try checkStop(stopBox)
        guard try p.waitSignal(seconds: 12, shouldCancel: cancel) else {
            throw USBError.proto("HDMI SCDT/CKDT 없음 — 소스/케이블 확인")
        }
        cb.status("프레임 레지스터…")
        let fr = try p.programVideo(resolution: config.resolution)
        let geo = fr.geometry
        cb.geometry(geo)
        DebugLog.line(
            "capture: programVideo OK \(geo.label) pair=\(geo.linePairBytes) "
                + "stride=\(geo.stride) interlaced=\(geo.interlaced)"
        )

        cb.status("FPGA signal…")
        let sigDeadline = Date().addingTimeInterval(8.0)
        var last1A: UInt32 = 0
        var signalOK = false
        while Date() < sigDeadline {
            try checkStop(stopBox)
            last1A = (try? p.regRead(0x1A, timeout: 0.10)) ?? 0
            if p.vdoSignalValid(last1A) { signalOK = true; break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        DebugLog.line(String(format: "capture: FPGA 0x1A=%08X signal_valid=%@", last1A, "\(signalOK)"))
        guard signalOK else {
            throw USBError.proto(
                String(format: "FPGA signal_valid 없음 (0x1A=%08X) — U6T 전원/USB·HDMI 재연결", last1A)
            )
        }

        try? p.stopVideo()
        try? p.stopAudio()
        Thread.sleep(forTimeInterval: 0.03)
        device.clearHalt(SC.epVideo)
        device.clearHalt(SC.epAudio)
        // FX3 log pump does Data/string work on the libusb event thread — off while streaming.
        device.stopLogPump()

        let ring = VideoByteRing(slotCount: 2048, slotSize: SC.videoUrbSize)
        let videoBytes = VideoByteCounter()
        let audioBytes = VideoByteCounter()
        let assembler = PhaseLockedAssembler(geometry: geo)
        let audioSink = cb.audio

        try device.startVideoPump(rawHandler: { ptr, len in
            videoBytes.add(len)
            ring.write(bytes: ptr, length: len)
        })
        try device.startAudioPump(rawHandler: { ptr, len in
            audioBytes.add(len)
            audioSink(ptr, len)
        })
        Thread.sleep(forTimeInterval: 0.05)
        try checkStop(stopBox)

        // Keep EP 0x81 ring empty while arm*/SiI blocks — prevents SYNC drift.
        let armDiscard = StopBox()
        let discardThread = Thread {
            while !armDiscard.value {
                _ = ring.discardAll()
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        discardThread.qualityOfService = .userInteractive
        discardThread.start()
        defer { armDiscard.value = true }

        cb.status("arm video…")
        try p.armVideo(frame: fr, bytesSoFar: { videoBytes.value }, shouldCancel: cancel)
        guard videoBytes.value > 0 else { throw USBError.proto("arm 후에도 EP 0x81 0바이트") }

        // SiI audio after video is flowing. Failure → video-only (Stop still aborts).
        cb.status("audio SiI…")
        try p.selectAudioInput(config.audioInput)
        if config.audioInput == .hdmi {
            do {
                try p.enableSiiAudioOut(shouldCancel: cancel)
            } catch {
                if stopBox.value { throw error }
                DebugLog.line("audio: SiI enable failed \(error.localizedDescription) — continue video-only")
            }
        }

        cb.status("arm audio…")
        var rateGuess = 48_000
        if let sts = try? p.regRead(0x22, timeout: 0.05) {
            rateGuess = SuperCastProtocol.sampleRate(fromAdoSts: sts)
        }
        cb.audioRate(rateGuess)
        let arm = try p.armAudio(
            input: config.audioInput,
            configureSii: false,
            bytesSoFar: { audioBytes.value },
            shouldCancel: cancel
        )
        armDiscard.value = true
        Thread.sleep(forTimeInterval: 0.005)
        _ = ring.discardAll()
        assembler.resetBroken("pre-stream")
        if arm.rate != rateGuess { cb.audioRate(arm.rate) }

        cb.streaming()
        cb.status("SYNC 대기 · \(geo.label)")
        Thread.current.qualityOfService = .userInteractive

        var bytesWindow = 0
        var audioMark = audioBytes.value
        var windowStart = Date()
        var frames = 0
        var lastFrameAt = Date()
        let w = assembler.displayWidth
        let h = assembler.displayHeight
        let videoSink = cb.video
        let fieldsPerFrame = geo.interlaced ? 2 : 1

        while !stopBox.value {
            if ring.takeOverflow() { assembler.resetBroken("ring_overflow") }
            let drained = ring.drain(maxCount: 256) { raw in
                bytesWindow += raw.count
                if let yuy2 = assembler.pushRaw(raw) {
                    frames += 1
                    lastFrameAt = Date()
                    // SYNC = one per field; the frame-ending SYNC is not counted yet.
                    let seq = fieldsPerFrame == 2 ? assembler.syncHits / 2 : assembler.syncHits
                    yuy2.withUnsafeBytes { videoSink($0, w, h, seq) }
                }
            }
            if drained == 0 { ring.wait(timeout: 0.002) }

            let now = Date()
            let dt = now.timeIntervalSince(windowStart)
            if dt >= 0.5 {
                let aNow = audioBytes.value
                let stats = Stats(
                    videoMBps: Double(bytesWindow) / dt / 1_000_000,
                    audioKBps: Double(aNow - audioMark) / dt / 1000,
                    frames: frames,
                    syncHits: assembler.syncHits,
                    mismatch: assembler.mismatch,
                    broken: assembler.broken
                )
                audioMark = aNow
                bytesWindow = 0
                windowStart = now
                cb.stats(stats)
                if let limit = config.noFrameTimeout, now.timeIntervalSince(lastFrameAt) > limit {
                    throw USBError.proto(String(format: "%.0f초 동안 프레임 없음 — 신호 변경/끊김", limit))
                }
            }
        }
        DebugLog.line("capture: stop requested — frames=\(frames)")
    }

    private func checkStop(_ box: StopBox) throws {
        if box.value { throw USBError.proto("중지됨") }
    }
}
