import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Encoders offered for recording. All run through VideoToolbox, which uses the
/// Apple Silicon media engines (H.264 / HEVC everywhere, ProRes on chips that have
/// a ProRes engine; other Macs fall back to Apple's software ProRes encoder).
enum RecordCodec: String, CaseIterable, Identifiable, Sendable {
    case proresHQ = "ProRes 422 HQ"
    case prores = "ProRes 422"
    case proresLT = "ProRes 422 LT"
    case hevc = "HEVC (H.265)"
    case h264 = "H.264 (AVC)"

    var id: String { rawValue }

    var isProRes: Bool {
        switch self {
        case .proresHQ, .prores, .proresLT: return true
        case .hevc, .h264: return false
        }
    }

    var videoCodec: AVVideoCodecType {
        switch self {
        case .proresHQ: return .proRes422HQ
        case .prores: return .proRes422
        case .proresLT: return .proRes422LT
        case .hevc: return .hevc
        case .h264: return .h264
        }
    }

    /// ProRes → QuickTime + uncompressed PCM (editing); HEVC/H.264 → MP4 + AAC (sharing).
    var fileType: AVFileType { isProRes ? .mov : .mp4 }
    var fileExtension: String { isProRes ? "mov" : "mp4" }

    /// Target bitrate for the long-GOP codecs, scaled by pixel rate.
    /// 1080p60 → HEVC ≈ 50 Mbps, H.264 ≈ 75 Mbps (visually lossless for game capture).
    func bitrate(width: Int, height: Int, fps: Double) -> Int {
        let pixelsPerSecond = Double(width * height) * fps
        let bitsPerPixel: Double = self == .hevc ? 0.40 : 0.60
        return Int(pixelsPerSecond * bitsPerPixel)
    }
}

/// Records the YUY2 frames + S16 stereo PCM that `CaptureEngine` delivers into a
/// movie file with AVAssetWriter.
///
/// Timing: both tracks run on the HDMI source's clock, not the Mac's. Video PTS =
/// source frame number (SYNC count from the assembler) × nominal frame period, so
/// frames lost on USB leave a gap instead of shifting the timeline; audio PTS =
/// sample count / nominal rate. Video and audio come from the same HDMI
/// source, so they stay in sync for hours even though that clock differs from the
/// host clock by tens of ppm. Output is constant frame rate.
///
/// Threading: `video` is called on the drain thread, `audio` on the libusb event
/// thread; both only copy and hand off to `queue`, which owns the writer.
final class Recorder: @unchecked Sendable {
    struct Status: Sendable {
        var recording = false
        var url: URL?
        var seconds: Double = 0
        var frames = 0
        var droppedFrames = 0
        var error: String?
    }

    enum RecorderError: LocalizedError {
        case notStreaming
        case alreadyRecording
        case setup(String)

        var errorDescription: String? {
            switch self {
            case .notStreaming: return "캡처 중이 아님 — Start 후 녹화"
            case .alreadyRecording: return "이미 녹화 중"
            case .setup(let m): return "녹화 시작 실패: \(m)"
            }
        }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "supercast-recorder", qos: .userInitiated)

    // --- guarded by `lock` (touched from capture threads + main) ---
    private var width = 0
    private var height = 0
    private var audioRate = 48_000
    private var rateMeter = FrameRateMeter()
    private var active: Session?
    private var lastStatus = Status()

    /// One recording. Its fields are only touched on `queue`, except the timing
    /// state, which lives under `lock`.
    private final class Session: @unchecked Sendable {
        let writer: AVAssetWriter
        let videoInput: AVAssetWriterInput
        let audioInput: AVAssetWriterInput
        let adaptor: AVAssetWriterInputPixelBufferAdaptor
        let pool: CVPixelBufferPool
        let url: URL
        let width: Int
        let height: Int
        let period: CMTime
        let audioRate: Int
        let colorAttachments: [CFString: CFString]
        var audioFormat: CMAudioFormatDescription?

        // timing (under Recorder.lock)
        var firstVideoHost: UInt64 = 0
        var lastVideoHost: UInt64 = 0
        var firstSequence = 0
        var lastSequence = 0
        var frameIndex: Int64 = -1
        var audioStartSamples: Int64?  // offset of first audio sample from video t=0, in samples
        var audioSamples: Int64 = 0

        // stats (under Recorder.lock)
        var frames = 0
        var dropped = 0          // all frames missing from the file
        var sourceDrops = 0      // lost before reaching us (USB / assembler)
        var encoderDrops = 0     // encoder could not keep up
        var stopping = false
        var failed: String?

        init(writer: AVAssetWriter, videoInput: AVAssetWriterInput, audioInput: AVAssetWriterInput,
             adaptor: AVAssetWriterInputPixelBufferAdaptor, pool: CVPixelBufferPool, url: URL,
             width: Int, height: Int, period: CMTime, audioRate: Int,
             colorAttachments: [CFString: CFString]) {
            self.writer = writer
            self.videoInput = videoInput
            self.audioInput = audioInput
            self.adaptor = adaptor
            self.pool = pool
            self.url = url
            self.width = width
            self.height = height
            self.period = period
            self.audioRate = audioRate
            self.colorAttachments = colorAttachments
        }
    }

    // MARK: - Capture-side input

    /// Audio sample rate negotiated by the capture engine.
    func setAudioRate(_ rate: Int) {
        lock.lock()
        audioRate = rate
        lock.unlock()
    }

    /// Every assembled frame (recording or not — keeps the frame-rate estimate warm).
    /// `buf` is `width*2` bytes per line YUY2, valid only during the call.
    func video(_ buf: UnsafeRawBufferPointer, width w: Int, height h: Int, sequence: Int) {
        let now = mach_absolute_time()
        lock.lock()
        if w != width || h != height {
            width = w
            height = h
            rateMeter = FrameRateMeter()
        }
        rateMeter.add(hostTime: now)
        guard let s = active, !s.stopping, w == s.width, h == s.height else {
            lock.unlock()
            return
        }
        // Frame index on the source clock. `sequence` counts SYNC markers, which can
        // themselves be lost when the USB ring overflows (a stall of several frames),
        // so for long gaps also trust the host clock.
        let periodNs = s.period.seconds * 1e9
        if s.frameIndex < 0 {
            s.frameIndex = 0
            s.firstVideoHost = now
            s.firstSequence = sequence
        } else {
            var step = max(1, sequence - s.lastSequence)
            let gapNs = Double(HostTime.nanoseconds(now &- s.lastVideoHost))
            if gapNs > periodNs * 3 { step = max(step, Int((gapNs / periodNs).rounded())) }
            if step > 1 {
                s.dropped += step - 1
                s.sourceDrops += step - 1
            }
            s.frameIndex += Int64(step)
        }
        s.lastSequence = sequence
        s.lastVideoHost = now
        let index = s.frameIndex
        lock.unlock()

        // Copy into a pooled CVPixelBuffer on this thread (~0.5 ms for 1080p),
        // then let the writer queue append it.
        var pbOut: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey: 16] as CFDictionary
        let rc = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, s.pool, aux, &pbOut)
        guard rc == kCVReturnSuccess, let pb = pbOut else {
            countDrop(s, encoder: true)  // encoder is behind: 16 frames already queued
            return
        }
        CVPixelBufferLockBaseAddress(pb, [])
        if let dst = CVPixelBufferGetBaseAddress(pb), let src = buf.baseAddress {
            let dstStride = CVPixelBufferGetBytesPerRow(pb)
            let srcStride = w * 2
            if dstStride == srcStride {
                memcpy(dst, src, min(buf.count, srcStride * h))
            } else {
                for y in 0 ..< h where (y + 1) * srcStride <= buf.count {
                    memcpy(dst + y * dstStride, src + y * srcStride, srcStride)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        CVBufferSetAttachments(pb, s.colorAttachments as CFDictionary, .shouldPropagate)

        let pts = CMTimeMultiply(s.period, multiplier: Int32(clamping: index))
        queue.async { [self] in
            guard s.writer.status == .writing else { return }
            if s.videoInput.isReadyForMoreMediaData {
                if !s.adaptor.append(pb, withPresentationTime: pts) {
                    fail(s, s.writer.error?.localizedDescription ?? "video append failed")
                    return
                }
                lock.lock()
                s.frames += 1
                lock.unlock()
            } else {
                countDrop(s, encoder: true)
            }
        }
    }

    /// One EP 0x83 transfer of S16LE stereo.
    func audio(_ ptr: UnsafePointer<UInt8>, length: Int) {
        let frames = length / 4
        guard frames > 0 else { return }
        let now = mach_absolute_time()
        lock.lock()
        guard let s = active, !s.stopping, s.frameIndex >= 0 else {
            lock.unlock()
            return
        }
        if s.audioStartSamples == nil {
            // Place the first packet relative to video t=0. Both host times mark the
            // *end* of a unit, so compare unit starts.
            let packetNs = Double(frames) / Double(s.audioRate) * 1e9
            let frameNs = s.period.seconds * 1e9
            let audioStartNs = Double(HostTime.nanoseconds(now)) - packetNs
            let videoStartNs = Double(HostTime.nanoseconds(s.firstVideoHost)) - frameNs
            s.audioStartSamples = Int64(((audioStartNs - videoStartNs) / 1e9 * Double(s.audioRate)).rounded())
        }
        let startSample = s.audioStartSamples! + s.audioSamples
        s.audioSamples += Int64(frames)
        lock.unlock()

        // Trim the part that lands before video t=0.
        var skip = 0
        if startSample < 0 { skip = Int(min(Int64(frames), -startSample)) }
        guard skip < frames else { return }
        let data = Data(bytes: ptr + skip * 4, count: (frames - skip) * 4)
        let pts = CMTime(value: startSample + Int64(skip), timescale: CMTimeScale(s.audioRate))
        queue.async { [self] in
            guard s.writer.status == .writing else { return }
            guard let sb = makeAudioSampleBuffer(s, data: data, pts: pts) else { return }
            if s.audioInput.isReadyForMoreMediaData {
                if !s.audioInput.append(sb) {
                    fail(s, s.writer.error?.localizedDescription ?? "audio append failed")
                }
            }
        }
    }

    // MARK: - Control

    var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active != nil
    }

    func status() -> Status {
        lock.lock()
        defer { lock.unlock() }
        guard let s = active else { return lastStatus }
        return Status(
            recording: true,
            url: s.url,
            seconds: Double(max(s.frameIndex, 0)) * s.period.seconds,
            frames: s.frames,
            droppedFrames: s.dropped,
            error: s.failed
        )
    }

    /// Start writing to `folder`. Needs frames already flowing (to know size + rate).
    @discardableResult
    func start(codec: RecordCodec, folder: URL) throws -> URL {
        lock.lock()
        let w = width
        let h = height
        let rate = audioRate
        let fps = rateMeter.nominal
        let measuredFPS = rateMeter.measured
        let already = active != nil
        lock.unlock()
        if already { throw RecorderError.alreadyRecording }
        guard w > 0, h > 0, let fps else { throw RecorderError.notStreaming }

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Self.fileStamp.string(from: Date())
        let url = folder.appendingPathComponent("SuperCast_\(stamp).\(codec.fileExtension)")

        let s = try makeSession(codec: codec, url: url, width: w, height: h, fps: fps, audioRate: rate)
        lock.lock()
        if active != nil {
            lock.unlock()
            s.writer.cancelWriting()
            throw RecorderError.alreadyRecording
        }
        active = s
        lastStatus = Status(recording: true, url: url)
        lock.unlock()
        DebugLog.line(String(
            format: "record: start %@ %dx%d @ %@ fps (measured %.4f) audio %d Hz → %@",
            codec.rawValue, w, h, fps.label, measuredFPS ?? 0, rate, url.lastPathComponent
        ))
        return url
    }

    /// Finish the file. `completion` runs on the recorder queue.
    func stop(completion: (@Sendable (Status) -> Void)? = nil) {
        lock.lock()
        guard let s = active, !s.stopping else {
            let st = lastStatus
            lock.unlock()
            completion?(st)
            return
        }
        s.stopping = true
        lock.unlock()

        queue.async { [self] in
            let finish: @Sendable () -> Void = { [self] in
                lock.lock()
                var st = Status(
                    recording: false,
                    url: s.url,
                    seconds: Double(max(s.frameIndex + 1, 0)) * s.period.seconds,
                    frames: s.frames,
                    droppedFrames: s.dropped,
                    error: s.failed ?? (s.writer.status == .failed ? s.writer.error?.localizedDescription : nil)
                )
                if s.frames == 0 && st.error == nil { st.error = "프레임 없음" }
                lastStatus = st
                if active === s { active = nil }
                lock.unlock()
                DebugLog.line(String(
                    format: "record: stop %@ frames=%d dropped=%d (source %d, encoder %d) %.1fs status=%d %@",
                    s.url.lastPathComponent, st.frames, st.droppedFrames, s.sourceDrops, s.encoderDrops, st.seconds,
                    s.writer.status.rawValue, st.error ?? "OK"
                ))
                completion?(st)
            }
            guard s.writer.status == .writing else {
                if s.writer.status == .unknown { s.writer.cancelWriting() }
                finish()
                return
            }
            s.videoInput.markAsFinished()
            s.audioInput.markAsFinished()
            s.writer.finishWriting { finish() }
        }
    }

    /// Blocking stop for teardown paths (capture thread / app quit). Never call on main.
    func stopAndWait(timeout: TimeInterval = 10) {
        guard isRecording else { return }
        let sem = DispatchSemaphore(value: 0)
        stop { _ in sem.signal() }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            DebugLog.line("record: finishWriting did not complete within \(timeout)s")
        }
    }

    // MARK: - Internals

    private func countDrop(_ s: Session, encoder: Bool) {
        lock.lock()
        s.dropped += 1
        if encoder { s.encoderDrops += 1 }
        lock.unlock()
    }

    private func fail(_ s: Session, _ message: String) {
        lock.lock()
        let first = s.failed == nil
        if first { s.failed = message }
        lock.unlock()
        if first {
            DebugLog.line("record: writer failed — \(message)")
            stop()
        }
    }

    private func makeSession(
        codec: RecordCodec, url: URL, width w: Int, height h: Int,
        fps: FrameRate, audioRate: Int
    ) throws -> Session {
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: codec.fileType)
        } catch {
            throw RecorderError.setup(error.localizedDescription)
        }
        writer.shouldOptimizeForNetworkUse = false

        // HD → BT.709; SD → BT.601 (SMPTE-C primaries). Video range (16–235), as the
        // U6T delivers it.
        let hd = h >= 720
        let colorProps: [String: String] = [
            AVVideoColorPrimariesKey: hd ? AVVideoColorPrimaries_ITU_R_709_2 : AVVideoColorPrimaries_SMPTE_C,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: hd ? AVVideoYCbCrMatrix_ITU_R_709_2 : AVVideoYCbCrMatrix_ITU_R_601_4,
        ]
        let attachments: [CFString: CFString] = [
            kCVImageBufferColorPrimariesKey: hd ? kCVImageBufferColorPrimaries_ITU_R_709_2
                : kCVImageBufferColorPrimaries_SMPTE_C,
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCVImageBufferYCbCrMatrixKey: hd ? kCVImageBufferYCbCrMatrix_ITU_R_709_2
                : kCVImageBufferYCbCrMatrix_ITU_R_601_4,
        ]

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codec.videoCodec,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoColorPropertiesKey: colorProps,
        ]
        if !codec.isProRes {
            var props: [String: Any] = [
                AVVideoAverageBitRateKey: codec.bitrate(width: w, height: h, fps: fps.value),
                AVVideoExpectedSourceFrameRateKey: Int(fps.value.rounded()),
                AVVideoMaxKeyFrameIntervalKey: Int((fps.value * 2).rounded()),  // 2 s GOP
                AVVideoAllowFrameReorderingKey: true,
            ]
            props[AVVideoProfileLevelKey] = codec == .h264
                ? AVVideoProfileLevelH264HighAutoLevel
                : (kVTProfileLevel_HEVC_Main_AutoLevel as String)
            videoSettings[AVVideoCompressionPropertiesKey] = props
        }
        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
            throw RecorderError.setup("\(codec.rawValue) 설정을 이 Mac에서 쓸 수 없음")
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        videoInput.mediaTimeScale = fps.period.timescale

        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        let audioSettings: [String: Any] = codec.isProRes
            ? [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: audioRate,
                AVNumberOfChannelsKey: 2,
                AVChannelLayoutKey: layoutData,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            : [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: audioRate,
                AVNumberOfChannelsKey: 2,
                AVChannelLayoutKey: layoutData,
                AVEncoderBitRateKey: 256_000,
            ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(videoInput), writer.canAdd(audioInput) else {
            throw RecorderError.setup("입력 추가 불가")
        }
        writer.add(videoInput)
        writer.add(audioInput)

        // Frames go in as-is: YUY2 == kCVPixelFormatType_422YpCbCr8_yuvs (4:2:2, no
        // RGB round trip); VideoToolbox converts to whatever the encoder wants.
        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr8_yuvs,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput, sourcePixelBufferAttributes: pbAttrs
        )
        var poolOut: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary,
                                pbAttrs as CFDictionary, &poolOut)
        guard let pool = poolOut else { throw RecorderError.setup("pixel buffer pool") }

        guard writer.startWriting() else {
            throw RecorderError.setup(writer.error?.localizedDescription ?? "startWriting")
        }
        writer.startSession(atSourceTime: .zero)

        return Session(
            writer: writer, videoInput: videoInput, audioInput: audioInput, adaptor: adaptor,
            pool: pool, url: url, width: w, height: h, period: fps.period, audioRate: audioRate,
            colorAttachments: attachments
        )
    }

    private func makeAudioSampleBuffer(_ s: Session, data: Data, pts: CMTime) -> CMSampleBuffer? {
        if s.audioFormat == nil {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: Float64(s.audioRate),
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
            )
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
            CMAudioFormatDescriptionCreate(
                allocator: nil, asbd: &asbd,
                layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                magicCookieSize: 0, magicCookie: nil, extensions: nil,
                formatDescriptionOut: &s.audioFormat
            )
        }
        guard let fmt = s.audioFormat else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ) == noErr, let block else { return nil }
        data.withUnsafeBytes { raw in
            _ = CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count
            )
        }
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: fmt,
            sampleCount: data.count / 4, presentationTimeStamp: pts,
            packetDescriptions: nil, sampleBufferOut: &sb
        )
        return sb
    }

    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()
}

// MARK: - Frame rate

/// A broadcast frame rate as an exact rational period (e.g. 1001/60000 s).
struct FrameRate: Sendable {
    let period: CMTime
    var value: Double { Double(period.timescale) / Double(period.value) }
    var label: String { String(format: "%.3f", value) }

    static let standard: [FrameRate] = [
        FrameRate(period: CMTime(value: 1000, timescale: 60000)),   // 60
        FrameRate(period: CMTime(value: 1001, timescale: 60000)),   // 59.94
        FrameRate(period: CMTime(value: 1000, timescale: 50000)),   // 50
        FrameRate(period: CMTime(value: 1000, timescale: 30000)),   // 30
        FrameRate(period: CMTime(value: 1001, timescale: 30000)),   // 29.97
        FrameRate(period: CMTime(value: 1000, timescale: 25000)),   // 25
        FrameRate(period: CMTime(value: 1000, timescale: 24000)),   // 24
        FrameRate(period: CMTime(value: 1001, timescale: 24000)),   // 23.976
    ]
}

/// Frame rate from a least-squares fit of arrival time vs. frame number over the
/// whole stream (robust to per-frame wake-up jitter), snapped to the nearest
/// broadcast rate. Telling 60 from 59.94 (0.1 %) needs ~2 s of frames.
struct FrameRateMeter {
    private var origin: UInt64 = 0
    private var last: UInt64 = 0
    private var n = 0.0
    private var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
    private var index = 0.0

    mutating func add(hostTime t: UInt64) {
        // A long stall (signal glitch) restarts the measurement.
        if n > 0, HostTime.nanoseconds(t &- last) > 500_000_000 { self = FrameRateMeter() }
        if n == 0 { origin = t }
        last = t
        let y = Double(HostTime.nanoseconds(t &- origin)) / 1e9
        let x = index
        index += 1
        n += 1
        sx += x; sy += y; sxx += x * x; sxy += x * y
    }

    /// Frames per second (slope of the fit), after ≥ 1 s of frames.
    var measured: Double? {
        guard n >= 60 else { return nil }
        let den = n * sxx - sx * sx
        guard den > 0 else { return nil }
        let secondsPerFrame = (n * sxy - sx * sy) / den
        guard secondsPerFrame > 0 else { return nil }
        return 1 / secondsPerFrame
    }

    var nominal: FrameRate? {
        guard let fps = measured else { return nil }
        let best = FrameRate.standard.min { abs($0.value - fps) < abs($1.value - fps) }!
        // Not a broadcast rate (VRR / odd source): fall back to the measured value.
        if abs(best.value - fps) / fps > 0.01 {
            return FrameRate(period: CMTime(value: 1000, timescale: CMTimeScale((fps * 1000).rounded())))
        }
        return best
    }
}

enum HostTime {
    private static let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()

    static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        ticks / UInt64(timebase.denom) * UInt64(timebase.numer)
            + ticks % UInt64(timebase.denom) * UInt64(timebase.numer) / UInt64(timebase.denom)
    }
}
