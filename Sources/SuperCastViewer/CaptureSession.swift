import AppKit
import Foundation

@MainActor
final class CaptureSession: ObservableObject {
    /// One capture session per app — the AppDelegate needs it at quit time.
    static let shared = CaptureSession()

    enum State: Equatable {
        case idle
        case connecting
        case streaming
        case failed(String)
    }

    @Published var state: State = .idle
    @Published var statusText = "장치 대기"
    @Published var frameImage: NSImage?
    @Published var mbps: Double = 0
    @Published var frameCount: Int = 0
    @Published var resolution: CaptureResolution = .auto
    @Published var audioInput: AudioInputSource = .hdmi
    @Published var activeGeometry: VideoGeometry?
    @Published var audioKbps: Double = 0
    @Published var audioHz: Int = 0

    private let stopBox = StopBox()
    /// Serializes capture threads so Stop/Start (or app relaunch cleanup) never overlap.
    private let loopGate = LoopGate()

    func start() {
        guard state != .connecting, state != .streaming else { return }
        // Never double-open: if previous loop is still on USB, abort Start.
        if !loopGate.waitIdle(timeout: 2.0) {
            statusText = "이전 세션 정리 중…"
            if !loopGate.waitIdle(timeout: 4.0) {
                let msg = "이전 세션이 아직 USB를 점유 중 — Stop 후 재시도"
                state = .failed(msg)
                statusText = msg
                return
            }
        }
        stopBox.value = false
        state = .connecting
        statusText = "연결 중…"
        frameImage = nil
        mbps = 0
        frameCount = 0
        activeGeometry = nil
        audioKbps = 0
        audioHz = 0

        let box = stopBox
        let gate = loopGate
        let mode = resolution
        let audIn = audioInput
        gate.markRunning(true)
        Thread.detachNewThread { [weak self] in
            defer { gate.markRunning(false) }
            self?.runCaptureLoop(stopBox: box, resolution: mode, audioInput: audIn)
        }
    }

    func stop() {
        stopBox.value = true
        statusText = "중지 중…"
    }

    /// True while a capture thread owns the USB device.
    var isCaptureThreadAlive: Bool { !loopGate.waitIdle(timeout: 0) }

    /// App quit: request stop and call `completion` on the main thread once the
    /// capture thread has stopped the FPGA streams, cancelled every URB and
    /// closed the device — or after `timeout`. Never blocks the main thread
    /// (the old blocking `stopAndWait` deadlocked against work the capture
    /// thread had to run on main, so the app exited mid-teardown and left the
    /// U6T streaming with nobody reading → device wedged until replug).
    func stopForTermination(timeout: TimeInterval = 8.0, completion: @escaping @MainActor (Bool) -> Void) {
        stop()
        let gate = loopGate
        DispatchQueue.global(qos: .userInitiated).async {
            let idle = gate.waitIdle(timeout: timeout)
            if !idle {
                DebugLog.line(String(format: "capture: teardown not finished after %.1fs — quitting anyway", timeout))
            } else {
                DebugLog.line("capture: teardown complete — OK to quit")
            }
            // RunLoop (common modes) rather than the GCD main queue: this must also
            // fire while AppKit spins its .terminateLater modal loop.
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { completion(idle) }
            }
        }
    }

    private nonisolated func runCaptureLoop(
        stopBox: StopBox,
        resolution: CaptureResolution,
        audioInput: AudioInputSource
    ) {
        let pcm = PCMPlayer()
        defer { pcm.stop() }

        // Display path: drain thread drops the newest frame here; a separate
        // convert thread turns it into an NSImage at ≤60 fps.
        let latestLock = NSLock()
        var latestYUY2: Data?
        var frameCount = 0
        var dims = (w: 0, h: 0)
        let convertStop = StopBox()
        defer { convertStop.value = true }
        var convertStarted = false

        func startConvertThread(width: Int, height: Int) {
            let convertThread = Thread { [weak self] in
                let rgba = UnsafeMutablePointer<UInt8>.allocate(capacity: width * height * 4)
                defer { rgba.deallocate() }
                while !convertStop.value && !stopBox.value {
                    latestLock.lock()
                    let frame = latestYUY2
                    latestYUY2 = nil
                    let fc = frameCount
                    latestLock.unlock()
                    if let frame,
                       let cg = YUY2Converter.makeCGImage(yuy2: frame, width: width, height: height, rgbaScratch: rgba) {
                        let img = NSImage(cgImage: cg, size: NSSize(width: width, height: height))
                        self?.publish {
                            $0.frameImage = img
                            $0.frameCount = fc
                        }
                    }
                    Thread.sleep(forTimeInterval: 1.0 / 60.0)
                }
            }
            convertThread.name = "supercast-convert"
            convertThread.qualityOfService = .userInitiated
            convertThread.start()
        }

        var callbacks = CaptureEngine.Callbacks()
        callbacks.status = { [weak self] text in self?.publish { $0.statusText = text } }
        callbacks.geometry = { [weak self] geo in self?.publish { $0.activeGeometry = geo } }
        callbacks.audioRate = { [weak self] rate in
            do { try pcm.start(sampleRate: rate, channels: 2) } catch {
                DebugLog.line("audio: player start failed \(error.localizedDescription) — video only")
            }
            self?.publish { $0.audioHz = rate }
        }
        callbacks.streaming = { [weak self] in self?.publish { $0.state = .streaming } }
        callbacks.audio = { ptr, len in pcm.push(bytes: ptr, length: len) }
        callbacks.video = { buf, w, h in
            if !convertStarted {
                convertStarted = true
                dims = (w, h)
                startConvertThread(width: w, height: h)
            }
            guard w == dims.w, h == dims.h else { return }
            let copy = Data(buf)
            latestLock.lock()
            latestYUY2 = copy
            frameCount += 1
            latestLock.unlock()
        }
        var silenceTicks = 0
        callbacks.stats = { [weak self] st in
            let levels = pcm.takeLevels()
            if st.audioKBps > 50, levels.peak < 32 {
                silenceTicks += 1
                if silenceTicks == 4 || silenceTicks == 40 {
                    DebugLog.line("audio: silence tick \(silenceTicks) peak=\(levels.peak)")
                }
            } else if levels.peak >= 32 {
                silenceTicks = 0
            }
            DebugLog.line(String(
                format: "capture: %.1f MB/s frames=%d sync=%d mism=%d broken=%d audio=%.1f KB/s (%@) peak=%d nz=%d%%",
                st.videoMBps, st.frames, st.syncHits, st.mismatch, st.broken,
                st.audioKBps, levels.layout, levels.peak, levels.nonzeroPct
            ))
            self?.publish {
                $0.mbps = st.videoMBps
                $0.audioKbps = st.audioKBps
                let label = $0.activeGeometry?.label ?? ""
                $0.statusText = st.frames == 0
                    ? String(format: "SYNC 대기 · %@ · %.0f MB/s", label, st.videoMBps)
                    : String(format: "%@ · %.0f MB/s · %d f · aud %.0f KB/s pk%d",
                             label, st.videoMBps, st.frames, st.audioKBps, levels.peak)
            }
        }

        let engine = CaptureEngine(
            config: .init(resolution: resolution, audioInput: audioInput, noFrameTimeout: nil),
            callbacks: callbacks
        )
        do {
            try engine.run(stop: stopBox)
            publish {
                $0.state = .idle
                $0.statusText = "중지됨"
                $0.mbps = 0
                $0.audioKbps = 0
            }
        } catch {
            DebugLog.line("capture: FAIL \(error.localizedDescription)")
            var message = error.localizedDescription
            if stopBox.value {
                publish {
                    $0.state = .idle
                    $0.statusText = "중지됨"
                }
                return
            }
            if message.contains("RoseReg") || message.contains("McCmd 30") || message.contains("9B=0") {
                message = "장치 행 — 다시 Start (안 되면 U6T 전원/USB 재연결)"
            }
            publish {
                $0.state = .failed(message)
                $0.statusText = message
            }
        }
    }

    private nonisolated func publish(_ body: @MainActor @escaping (CaptureSession) -> Void) {
        Task { @MainActor in
            body(self)
        }
    }
}
