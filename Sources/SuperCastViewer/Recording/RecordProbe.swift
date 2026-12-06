import AVFoundation
import Foundation

/// Headless recorder check without the capture card:
///   SuperCastViewer --record-test [--codec all|"ProRes 422 HQ"|…] [--secs 3] [--fps 60|59.94|50]
///                                 [--size 1920x1080] [--out DIR]
/// Feeds synthetic YUY2 colour bars (moving white bar) + a 1 kHz tone in real time
/// through `Recorder` exactly like the capture threads do, then opens each file with
/// AVFoundation and prints codec, colour tags, frame count, frame rate and A/V start.
enum RecordProbe {
    static func run(_ args: [String]) -> Int {
        func arg(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        func out(_ s: String) {
            print(s)
            DebugLog.line("record-test: \(s)")
        }
        if let path = arg("--inspect") {
            // `--record-test --inspect FILE`: just report on an existing recording.
            _ = inspect(url: URL(fileURLWithPath: path), codec: .hevc, expectFrames: -1, log: out)
            return 0
        }
        let secs = Double(arg("--secs") ?? "3") ?? 3
        let fps = Double(arg("--fps") ?? "60") ?? 60
        let size = (arg("--size") ?? "1920x1080").split(separator: "x").compactMap { Int($0) }
        let (w, h) = size.count == 2 ? (size[0], size[1]) : (1920, 1080)
        let folder = URL(fileURLWithPath: arg("--out") ?? NSTemporaryDirectory())
            .appendingPathComponent("supercast-record-test", isDirectory: true)
        let codecs: [RecordCodec] = {
            let name = arg("--codec") ?? "all"
            if name == "all" { return RecordCodec.allCases }
            return RecordCodec.allCases.filter { $0.rawValue.lowercased().contains(name.lowercased()) }
        }()

        var failures = 0
        for codec in codecs {
            let recorder = Recorder()
            recorder.setAudioRate(48_000)
            let stop = StopBox()
            let feeders = startFeeders(recorder: recorder, width: w, height: h, fps: fps, stop: stop)
            Thread.sleep(forTimeInterval: 1.5)  // frame-rate meter warm-up
            let url: URL
            do {
                url = try recorder.start(codec: codec, folder: folder)
            } catch {
                out("\(codec.rawValue): START FAIL \(error.localizedDescription)")
                failures += 1
                stop.value = true
                feeders.forEach { $0.wait() }
                continue
            }
            Thread.sleep(forTimeInterval: secs)
            let t0 = Date()
            recorder.stopAndWait()
            let finishMs = Date().timeIntervalSince(t0) * 1000
            stop.value = true
            feeders.forEach { $0.wait() }
            let st = recorder.status()
            if let err = st.error {
                out("\(codec.rawValue): FAIL \(err)")
                failures += 1
                continue
            }
            out(String(format: "%@: wrote %d frames, dropped %d, finish %.0f ms", codec.rawValue,
                       st.frames, st.droppedFrames, finishMs))
            if !inspect(url: url, codec: codec, expectFrames: st.frames, log: out) { failures += 1 }
        }
        out(failures == 0 ? "ALL OK → \(folder.path)" : "\(failures) FAILED")
        return failures == 0 ? 0 : 1
    }

    /// Video at `fps` on one thread, 10 ms audio packets on another (like EP 0x81 / 0x83).
    private static func startFeeders(recorder: Recorder, width w: Int, height h: Int, fps: Double,
                                     stop: StopBox) -> [DispatchSemaphore] {
        let vDone = DispatchSemaphore(value: 0)
        let aDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var frame = [UInt8](repeating: 0, count: w * h * 2)
            // 75 % colour bars in BT.709 video range (Y, Cb, Cr).
            let bars: [(UInt8, UInt8, UInt8)] = [
                (180, 128, 128), (168, 44, 136), (145, 147, 44), (133, 63, 52),
                (63, 193, 204), (51, 109, 212), (28, 212, 120), (16, 128, 128),
            ]
            let period = 1.0 / fps
            let start = Date()
            var n = 0
            while !stop.value {
                let barX = (n * 8) % w
                for y in 0 ..< h {
                    let row = y * w * 2
                    var x = 0
                    while x < w {
                        let (yy, cb, cr) = (x >= barX && x < barX + 16) ? (235, 128, 128) : bars[x * 8 / w]
                        frame[row + x * 2] = yy
                        frame[row + x * 2 + 1] = cb
                        frame[row + x * 2 + 2] = yy
                        frame[row + x * 2 + 3] = cr
                        x += 2
                    }
                }
                frame.withUnsafeBytes { recorder.video($0, width: w, height: h, sequence: n) }
                n += 1
                let next = start.addingTimeInterval(Double(n) * period)
                let wait = next.timeIntervalSinceNow
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            vDone.signal()
        }
        Thread.detachNewThread {
            let frames = 480  // 10 ms @ 48 kHz
            var pkt = [Int16](repeating: 0, count: frames * 2)
            var phase = 0.0
            let start = Date()
            var n = 0
            while !stop.value {
                for i in 0 ..< frames {
                    let v = Int16(sin(phase) * 8000)
                    pkt[i * 2] = v
                    pkt[i * 2 + 1] = v
                    phase += 2 * .pi * 1000 / 48_000
                }
                pkt.withUnsafeBytes {
                    recorder.audio($0.bindMemory(to: UInt8.self).baseAddress!, length: frames * 4)
                }
                n += 1
                let wait = start.addingTimeInterval(Double(n) * 0.01).timeIntervalSinceNow
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            aDone.signal()
        }
        return [vDone, aDone]
    }

    private static func inspect(url: URL, codec: RecordCodec, expectFrames: Int,
                                log: (String) -> Void) -> Bool {
        let asset = AVURLAsset(url: url)
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (v: AVAssetTrack?, a: AVAssetTrack?, dur: CMTime) = (nil, nil, .zero)
        Task {
            let v = try? await asset.loadTracks(withMediaType: .video).first
            let a = try? await asset.loadTracks(withMediaType: .audio).first
            let d = (try? await asset.load(.duration)) ?? .zero
            result = (v, a, d)
            sem.signal()
        }
        sem.wait()
        guard let vt = result.v, let at = result.a else {
            log("  ✗ missing track (video=\(result.v != nil) audio=\(result.a != nil))")
            return false
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        let vfd = (vt.formatDescriptions as! [CMFormatDescription]).first!
        let afd = (at.formatDescriptions as! [CMFormatDescription]).first!
        let fourcc = { (c: FourCharCode) -> String in
            String(bytes: [24, 16, 8, 0].map { UInt8((c >> $0) & 0xFF) }, encoding: .ascii) ?? "?"
        }
        let ext = CMFormatDescriptionGetExtensions(vfd) as? [String: Any] ?? [:]
        let matrix = ext[kCVImageBufferYCbCrMatrixKey as String] as? String ?? "-"
        let prim = ext[kCVImageBufferColorPrimariesKey as String] as? String ?? "-"
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(afd)?.pointee

        // Count video samples + first PTS of each track.
        var vCount = 0
        var vFirst = CMTime.invalid
        var aFirst = CMTime.invalid
        var aEnd = CMTime.zero
        if let reader = try? AVAssetReader(asset: asset) {
            let vo = AVAssetReaderTrackOutput(track: vt, outputSettings: nil)
            let ao = AVAssetReaderTrackOutput(track: at, outputSettings: nil)
            reader.add(vo)
            reader.add(ao)
            reader.startReading()
            while let sb = vo.copyNextSampleBuffer() {
                let n = CMSampleBufferGetNumSamples(sb)
                if n > 0 {
                    if !vFirst.isValid { vFirst = CMSampleBufferGetPresentationTimeStamp(sb) }
                    vCount += n
                }
            }
            while let sb = ao.copyNextSampleBuffer() {
                if CMSampleBufferGetNumSamples(sb) == 0 { continue }
                if !aFirst.isValid { aFirst = CMSampleBufferGetPresentationTimeStamp(sb) }
                aEnd = CMTimeAdd(CMSampleBufferGetPresentationTimeStamp(sb), CMSampleBufferGetDuration(sb))
            }
        }
        let durS = result.dur.seconds
        log(String(
            format: "  %@ %@ %dx%d  %.3f fps  frames=%d  dur=%.2fs  %.1f Mbps  matrix=%@ prim=%@",
            url.lastPathComponent, fourcc(CMFormatDescriptionGetMediaSubType(vfd)),
            Int(vt.naturalSize.width), Int(vt.naturalSize.height), vt.nominalFrameRate, vCount, durS,
            Double(size) * 8 / max(durS, 0.001) / 1e6, matrix, prim
        ))
        log(String(
            format: "  audio %@ %.0f Hz %dch  start v=%.3fs a=%.3fs  audio end=%.2fs",
            fourcc(CMFormatDescriptionGetMediaSubType(afd)), asbd?.mSampleRate ?? 0,
            asbd?.mChannelsPerFrame ?? 0, vFirst.seconds, aFirst.seconds, aEnd.seconds
        ))
        let ok = vCount == expectFrames && vCount > 0 && abs(aEnd.seconds - durS) < 0.25
        if !ok { log("  ✗ mismatch (expected \(expectFrames) frames, A/V length within 0.25 s)") }
        return ok
    }
}
