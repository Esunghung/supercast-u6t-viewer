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
    /// True once the first frame reached the preview layer.
    @Published var hasVideo = false
    nonisolated let preview = PreviewSink()
    @Published var mbps: Double = 0
    @Published var frameCount: Int = 0
    @Published var resolution: CaptureResolution = .auto
    @Published var audioInput: AudioInputSource = .hdmi
    @Published var activeGeometry: VideoGeometry?
    @Published var audioKbps: Double = 0
    @Published var audioHz: Int = 0

    // Recording
    nonisolated let recorder = Recorder()
    @Published var isRecording = false
    @Published var recordStatus = ""
    @Published var recordCodec: RecordCodec =
        RecordCodec(rawValue: UserDefaults.standard.string(forKey: "recordCodec") ?? "") ?? .proresHQ {
        didSet { UserDefaults.standard.set(recordCodec.rawValue, forKey: "recordCodec") }
    }
    @Published var recordFolder: URL =
        UserDefaults.standard.url(forKey: "recordFolder")
        ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SuperCast", isDirectory: true) {
        didSet { UserDefaults.standard.set(recordFolder, forKey: "recordFolder") }
    }
    /// Last finished recording (for "Show in Finder").
    @Published var lastRecording: URL?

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
        hasVideo = false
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

    // MARK: - Recording

    func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    func startRecording() {
        guard state == .streaming else { return }
        do {
            try recorder.start(codec: recordCodec, folder: recordFolder)
            isRecording = true
            recordStatus = "REC 00:00:00"
        } catch {
            recordStatus = error.localizedDescription
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        recordStatus = "저장 중…"
        recorder.stop { [weak self] st in
            self?.publish { $0.recordingFinished(st) }
        }
    }

    private func recordingFinished(_ st: Recorder.Status) {
        isRecording = false
        lastRecording = st.url
        if let err = st.error {
            recordStatus = "녹화 실패: \(err)"
        } else {
            recordStatus = String(
                format: "저장됨 %@ · %@%@", st.url?.lastPathComponent ?? "", Self.clock(st.seconds),
                st.droppedFrames > 0 ? " · drop \(st.droppedFrames)" : ""
            )
        }
    }

    nonisolated static func clock(_ seconds: Double) -> String {
        let t = Int(seconds)
        return String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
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
        // A capture app must not be App-Napped / timer-coalesced when its window is in
        // the background: throttled threads fall behind the USB stream and lose frames.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled],
            reason: "SuperCast U6T capture"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }

        let pcm = PCMPlayer()
        defer { pcm.stop() }
        let recorder = self.recorder
        // Capture ending for any reason (Stop, quit, signal lost) finalizes the file first.
        defer {
            if recorder.isRecording {
                recorder.stopAndWait()
                let st = recorder.status()
                publish { $0.recordingFinished(st) }
            }
        }

        // Display path: frames go straight to the GPU preview layer (no CPU colour
        // conversion). `SC_NO_PREVIEW=1` disables it (diagnostics).
        let preview = self.preview
        let previewOn = ProcessInfo.processInfo.environment["SC_NO_PREVIEW"] == nil
        var sawFrame = false
        defer { DispatchQueue.main.async { preview.clear() } }

        var callbacks = CaptureEngine.Callbacks()
        callbacks.status = { [weak self] text in self?.publish { $0.statusText = text } }
        callbacks.geometry = { [weak self] geo in self?.publish { $0.activeGeometry = geo } }
        callbacks.audioRate = { [weak self] rate in
            do { try pcm.start(sampleRate: rate, channels: 2) } catch {
                DebugLog.line("audio: player start failed \(error.localizedDescription) — video only")
            }
            recorder.setAudioRate(rate)
            self?.publish { $0.audioHz = rate }
        }
        callbacks.streaming = { [weak self] in self?.publish { $0.state = .streaming } }
        callbacks.audio = { ptr, len in
            pcm.push(bytes: ptr, length: len)
            recorder.audio(ptr, length: len)
        }
        callbacks.video = { [weak self] buf, w, h, seq in
            recorder.video(buf, width: w, height: h, sequence: seq)
            if previewOn { preview.push(buf, width: w, height: h) }
            if !sawFrame {
                sawFrame = true
                self?.publish { $0.hasVideo = true }
            }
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
            let rec = recorder.status()
            self?.publish {
                if rec.recording {
                    $0.recordStatus = rec.error.map { "녹화 오류: \($0)" }
                        ?? ("REC " + Self.clock(rec.seconds)
                            + (rec.droppedFrames > 0 ? " · drop \(rec.droppedFrames)" : ""))
                }
                $0.mbps = st.videoMBps
                $0.frameCount = st.frames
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
