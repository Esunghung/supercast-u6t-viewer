import AVFoundation
import Foundation
import os

/// Plays EP 0x83 PCM through AVAudioEngine.
///
/// Wire format (verified on device 2026-12-06 with MC_START_AUDIO p1:p2 = 0x0780):
/// interleaved **S16LE stereo**, one 1920-byte bulk transfer per 10 ms @ 48 kHz
/// (1764 B @ 44.1 kHz). No padding slots, no gain needed.
///
/// Threading: nothing here touches the main thread. `push` runs on the libusb
/// event thread, the render block on the Core Audio IO thread, start/stop on the
/// capture thread. (The old player used `DispatchQueue.main.sync`, which
/// deadlocked against `stopAndWait` on the main thread at app quit.)
final class PCMPlayer: @unchecked Sendable {
    private let engineLock = NSLock()
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configObserver: NSObjectProtocol?
    private var sampleRate: Double = 48_000

    private let ring = StereoRing(capacityFrames: 48_000)

    // Level meter (libusb thread writes, capture thread reads).
    private var meterLock = os_unfair_lock()
    private var peak = 0
    private var nonzero = 0
    private var sampleCount = 0

    private var loggedFirst = false
    private var dumpFile: FileHandle?
    private var dumpLeft = 0

    var rateHz: Int { Int(sampleRate) }

    func start(sampleRate: Int, channels: Int = 2) throws {
        _ = channels
        engineLock.lock()
        defer { engineLock.unlock() }
        stopLocked()

        self.sampleRate = Double(max(sampleRate, 8_000))
        ring.reset(sampleRate: self.sampleRate)
        loggedFirst = false

        let path = "/tmp/supercast-audio.raw"
        FileManager.default.createFile(atPath: path, contents: nil)
        dumpFile = FileHandle(forWritingAtPath: path)
        dumpLeft = 512 * 1024

        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: self.sampleRate, channels: 2) else {
            throw USBError.proto("AVAudioFormat 생성 실패")
        }
        let ring = self.ring
        let node = AVAudioSourceNode(format: fmt) { _, _, frameCount, abl -> OSStatus in
            let bufs = UnsafeMutableAudioBufferListPointer(abl)
            guard bufs.count >= 2,
                  let l = bufs[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = bufs[1].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            ring.read(left: l, right: r, frames: Int(frameCount))
            return noErr
        }
        let eng = AVAudioEngine()
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: fmt)
        eng.mainMixerNode.outputVolume = 1.0
        eng.prepare()
        try eng.start()
        engine = eng
        sourceNode = node

        // Output device switched (headphones, AirPlay…) → engine stops; restart it.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: eng, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.engineLock.lock()
            defer { self.engineLock.unlock() }
            guard let e = self.engine, e === eng, !e.isRunning else { return }
            do {
                try e.start()
                DebugLog.line("audio: engine restarted after output change")
            } catch {
                DebugLog.line("audio: engine restart failed \(error.localizedDescription)")
            }
        }

        let hw = eng.outputNode.outputFormat(forBus: 0).sampleRate
        DebugLog.line("audio: PCMPlayer start \(Int(self.sampleRate)) Hz S16LE stereo (hw≈\(Int(hw)))")
    }

    func stop() {
        engineLock.lock()
        stopLocked()
        engineLock.unlock()
    }

    private func stopLocked() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if let engine {
            engine.stop()
            if let sourceNode { engine.detach(sourceNode) }
        }
        engine = nil
        sourceNode = nil
        try? dumpFile?.close()
        dumpFile = nil
    }

    func takeLevels() -> (peak: Int, nonzeroPct: Int, layout: String) {
        os_unfair_lock_lock(&meterLock)
        let p = peak
        let n = sampleCount > 0 ? (nonzero * 100) / sampleCount : 0
        peak = 0
        nonzero = 0
        sampleCount = 0
        os_unfair_lock_unlock(&meterLock)
        let ms = Int(ring.bufferedSeconds * 1000)
        return (p, n, "S16x2 buf\(ms)ms")
    }

    /// Called on the libusb event thread with one EP 0x83 transfer.
    func push(bytes: UnsafePointer<UInt8>, length: Int) {
        let frames = length / 4
        guard frames > 0 else { return }

        if dumpLeft > 0, let fh = dumpFile {
            let take = min(frames * 4, dumpLeft)
            fh.write(Data(bytes: bytes, count: take))
            dumpLeft -= take
        }
        if !loggedFirst {
            loggedFirst = true
            let hex = (0 ..< min(length, 32)).map { String(format: "%02X", bytes[$0]) }.joined(separator: " ")
            DebugLog.line("audio: firstURB len=\(length) hex[\(hex)]")
        }

        var localPeak = 0
        var localNZ = 0
        bytes.withMemoryRebound(to: Int16.self, capacity: frames * 2) { s in
            ring.write(frames: frames) { i in
                let l = Int16(littleEndian: s[i * 2])
                let r = Int16(littleEndian: s[i * 2 + 1])
                let al = abs(Int(l)), ar = abs(Int(r))
                if al > localPeak { localPeak = al }
                if ar > localPeak { localPeak = ar }
                if al > 64 || ar > 64 { localNZ += 1 }
                return (Float(l) * (1.0 / 32768.0), Float(r) * (1.0 / 32768.0))
            }
        }
        os_unfair_lock_lock(&meterLock)
        if localPeak > peak { peak = localPeak }
        nonzero += localNZ
        sampleCount += frames
        os_unfair_lock_unlock(&meterLock)
    }
}

/// Lock-protected stereo FIFO with a small jitter buffer and drift control.
///
/// * Render waits until `prefill` is buffered (after start / underrun) → no crackle.
/// * If the device clock runs faster than the output clock and the buffer grows
///   past `maxLatency`, the oldest audio is dropped back to `target` — keeps A/V
///   latency bounded instead of drifting seconds behind the picture.
final class StereoRing: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private let capacity: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private var readIdx = 0
    private var count = 0
    private var primed = false
    private var prefill = 2_400 // 50 ms @ 48k
    private var target = 3_840 // 80 ms
    private var maxFill = 9_600 // 200 ms
    private var rate: Double = 48_000
    private(set) var underruns = 0
    private(set) var drops = 0

    init(capacityFrames: Int) {
        capacity = capacityFrames
        left = .allocate(capacity: capacityFrames)
        right = .allocate(capacity: capacityFrames)
        left.initialize(repeating: 0, count: capacityFrames)
        right.initialize(repeating: 0, count: capacityFrames)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    func reset(sampleRate: Double) {
        os_unfair_lock_lock(&lock)
        rate = sampleRate
        prefill = Int(sampleRate * 0.050)
        target = Int(sampleRate * 0.080)
        maxFill = Int(sampleRate * 0.200)
        readIdx = 0
        count = 0
        primed = false
        underruns = 0
        drops = 0
        os_unfair_lock_unlock(&lock)
    }

    var bufferedSeconds: Double {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return Double(count) / rate
    }

    func write(frames: Int, sample: (Int) -> (Float, Float)) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        var w = (readIdx + count) % capacity
        for i in 0 ..< frames {
            let (l, r) = sample(i)
            left[w] = l
            right[w] = r
            w += 1
            if w == capacity { w = 0 }
        }
        count += frames
        if count > capacity {
            // Hard overflow (player not running) — keep newest.
            let over = count - capacity
            readIdx = (readIdx + over) % capacity
            count = capacity
        }
        if count > maxFill {
            let drop = count - target
            readIdx = (readIdx + drop) % capacity
            count -= drop
            drops += 1
        }
    }

    func read(left outL: UnsafeMutablePointer<Float>, right outR: UnsafeMutablePointer<Float>, frames: Int) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        if !primed {
            if count >= prefill {
                primed = true
            } else {
                outL.update(repeating: 0, count: frames)
                outR.update(repeating: 0, count: frames)
                return
            }
        }
        let n = min(frames, count)
        var r = readIdx
        for i in 0 ..< n {
            outL[i] = left[r]
            outR[i] = right[r]
            r += 1
            if r == capacity { r = 0 }
        }
        readIdx = r
        count -= n
        if n < frames {
            (outL + n).update(repeating: 0, count: frames - n)
            (outR + n).update(repeating: 0, count: frames - n)
            primed = false
            underruns += 1
        }
    }
}
