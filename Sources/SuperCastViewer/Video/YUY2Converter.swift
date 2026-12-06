import CoreGraphics
import Foundation

enum YUY2Converter {
    static let syncMagic: UInt64 = 0xEDCBA987_12345670
    static let syncTail: [UInt8] = [0x56, 0x34, 0x12, 0x87, 0xA9, 0xCB, 0xED]

    /// Opus find_sync — SYNC may sit anywhere in a pair+8 transfer.
    static func findSync(_ raw: UnsafeRawBufferPointer) -> Int? {
        let n = raw.count
        guard n >= 8, let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
        var i = 1
        while i + 7 <= n {
            var hit = -1
            var j = i
            while j + 7 <= n {
                if base[j] == syncTail[0],
                   base[j + 1] == syncTail[1],
                   base[j + 2] == syncTail[2],
                   base[j + 3] == syncTail[3],
                   base[j + 4] == syncTail[4],
                   base[j + 5] == syncTail[5],
                   base[j + 6] == syncTail[6] {
                    hit = j
                    break
                }
                j += 1
            }
            guard hit >= 1 else { return nil }
            if (base[hit - 1] & 0xF0) == 0x70 { return hit - 1 }
            i = hit + 1
        }
        return nil
    }

    /// Write YUY2 → RGBA8 into a preallocated buffer (`width*height*4` bytes).
    static func yuy2ToRGBA(
        yuy2: UnsafeRawPointer,
        yuy2Count: Int,
        width: Int,
        height: Int,
        rgba: UnsafeMutablePointer<UInt8>
    ) {
        let need = width * height * 2
        guard yuy2Count >= need else { return }
        let src = yuy2.assumingMemoryBound(to: UInt8.self)
        var si = 0
        var di = 0
        let px = width * height
        var p = 0
        while p + 1 < px {
            let y0 = Int(src[si])
            let u = Int(src[si + 1])
            let y1 = Int(src[si + 2])
            let v = Int(src[si + 3])
            si += 4
            for y in [y0, y1] {
                let c = y - 16
                let d = u - 128
                let e = v - 128
                rgba[di] = UInt8(max(0, min(255, (298 * c + 409 * e + 128) >> 8)))
                rgba[di + 1] = UInt8(max(0, min(255, (298 * c - 100 * d - 208 * e + 128) >> 8)))
                rgba[di + 2] = UInt8(max(0, min(255, (298 * c + 516 * d + 128) >> 8)))
                rgba[di + 3] = 255
                di += 4
                p += 1
            }
        }
    }

    static func makeCGImage(
        yuy2: Data,
        width: Int,
        height: Int,
        rgbaScratch: UnsafeMutablePointer<UInt8>? = nil
    ) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.union(
                CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            )
        ), let dest = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }

        if let scratch = rgbaScratch {
            yuy2.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                yuy2ToRGBA(yuy2: base, yuy2Count: raw.count, width: width, height: height, rgba: scratch)
            }
            dest.update(from: scratch, count: width * height * 4)
        } else {
            yuy2.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                yuy2ToRGBA(yuy2: base, yuy2Count: raw.count, width: width, height: height, rgba: dest)
            }
        }
        return ctx.makeImage()
    }
}

/// Opus StreamAssembler with reserved field buffer (memcpy, no per-URB Data).
final class PhaseLockedAssembler {
    private let lock = NSLock()
    private let width: Int
    private let lines: Int
    private let stride: Int
    private let interlaced: Bool
    private let lineBytes: Int
    private let copyBytes: Int
    private let pair: Int
    private let fieldBytes: Int

    private let fieldBuf: UnsafeMutablePointer<UInt8>
    private let cropBuf: UnsafeMutablePointer<UInt8>
    private var fieldLen = 0
    private var armed = false
    private var field = 0
    private var lastField0: Data?
    private var loggedOffsets = 0
    private var outReuse: Data?

    private var _syncHits = 0
    private var _plus8NoSync = 0
    private var _broken = 0
    private var _waiting = 0
    private var _mismatch = 0
    private var _fieldTooLong = 0
    private var _offsetCounts: [Int: Int] = [:]
    private let _displayHeight: Int
    private let cropBytes: Int

    var syncHits: Int { lock.lock(); defer { lock.unlock() }; return _syncHits }
    var other7688: Int { lock.lock(); defer { lock.unlock() }; return _plus8NoSync }
    var broken: Int { lock.lock(); defer { lock.unlock() }; return _broken }
    var waiting: Int { lock.lock(); defer { lock.unlock() }; return _waiting }
    var mismatch: Int { lock.lock(); defer { lock.unlock() }; return _mismatch }
    var pairCount: Int { lock.lock(); defer { lock.unlock() }; return fieldLen / max(pair, 1) }
    var syncOffsetReport: String {
        lock.lock(); defer { lock.unlock() }
        return _offsetCounts.sorted { $0.value > $1.value }.prefix(5)
            .map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }
    var displayHeight: Int { _displayHeight }
    var displayWidth: Int { width }

    init(geometry: VideoGeometry, limit: Int = 0) {
        _ = limit
        width = geometry.width
        lines = geometry.height
        stride = geometry.stride
        interlaced = geometry.interlaced
        lineBytes = stride * 2
        copyBytes = width * 2
        pair = 2 * lineBytes
        fieldBytes = lines * lineBytes
        cropBytes = lines * copyBytes
        _displayHeight = interlaced ? lines * 2 : lines
        fieldBuf = .allocate(capacity: fieldBytes + pair + 16)
        cropBuf = .allocate(capacity: max(cropBytes, lines * 2 * copyBytes))
        outReuse = Data(count: interlaced ? lines * 2 * copyBytes : cropBytes)
    }

    deinit {
        fieldBuf.deallocate()
        cropBuf.deallocate()
    }

    func noteFrameSOF() {}

    func resetBroken(_ reason: String = "overflow") {
        lock.lock()
        defer { lock.unlock() }
        // Intentional settle discards are not "broken" stream events.
        let countBroken = !(reason.hasPrefix("post-arm") || reason.hasPrefix("pre-stream"))
        if countBroken, armed { _broken += 1 }
        armed = false
        fieldLen = 0
        lastField0 = nil
        DebugLog.line("assembler: reset \(reason)")
    }

    func pushRaw(_ raw: UnsafeRawBufferPointer) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let n = raw.count
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }

        if n == pair + 8 {
            guard let k = YUY2Converter.findSync(raw) else {
                _plus8NoSync += 1
                armed = false
                fieldLen = 0
                return nil
            }
            _offsetCounts[k, default: 0] += 1
            if loggedOffsets < 8 {
                loggedOffsets += 1
                DebugLog.line("assembler: SYNC offset=\(k) flags=\(base[k] & 0xF)")
            }
            var emitted: Data?
            if armed {
                appendLocked(base, count: k)
                emitted = finishFieldLocked()
            }
            _syncHits += 1
            field = Int(base[k] & 1)
            armed = true
            fieldLen = 0
            let rest = n - (k + 8)
            if rest > 0 {
                appendLocked(base.advanced(by: k + 8), count: rest)
            }
            return emitted
        }

        if n == pair {
            guard armed else {
                _waiting += 1
                return nil
            }
            appendLocked(base, count: n)
            if fieldLen > fieldBytes + pair {
                _fieldTooLong += 1
                armed = false
                fieldLen = 0
            }
            return nil
        }

        // Short/odd URB during settle — drop without tearing down lock.
        if n > 0, n < pair + 8 {
            return nil
        }
        _broken += 1
        armed = false
        fieldLen = 0
        return nil
    }

    private func appendLocked(_ src: UnsafePointer<UInt8>, count: Int) {
        guard count > 0 else { return }
        let room = fieldBytes + pair - fieldLen
        let n = min(count, max(room, 0))
        if n > 0 {
            fieldBuf.advanced(by: fieldLen).update(from: src, count: n)
            fieldLen += n
        }
    }

    private func finishFieldLocked() -> Data? {
        guard fieldLen == fieldBytes else {
            _mismatch += 1
            return nil
        }
        if !interlaced {
            return cropLocked()
        }
        if field == 0 {
            lastField0 = cropLocked()
            return nil
        }
        guard let f0 = lastField0 else { return nil }
        let f1 = cropLocked()
        lastField0 = nil
        // Weave f0/f1 lines.
        var out = Data(capacity: lines * 2 * copyBytes)
        f0.withUnsafeBytes { r0 in
            f1.withUnsafeBytes { r1 in
                let p0 = r0.bindMemory(to: UInt8.self).baseAddress!
                let p1 = r1.bindMemory(to: UInt8.self).baseAddress!
                for i in 0 ..< lines {
                    out.append(UnsafeBufferPointer(start: p0 + i * copyBytes, count: copyBytes))
                    out.append(UnsafeBufferPointer(start: p1 + i * copyBytes, count: copyBytes))
                }
            }
        }
        return out
    }

    private func cropLocked() -> Data {
        if copyBytes == lineBytes {
            cropBuf.update(from: fieldBuf, count: cropBytes)
        } else {
            for i in 0 ..< lines {
                cropBuf.advanced(by: i * copyBytes)
                    .update(from: fieldBuf.advanced(by: i * lineBytes), count: copyBytes)
            }
        }
        // Fresh Data copy — caller may keep it while we overwrite cropBuf next field.
        return Data(bytes: cropBuf, count: cropBytes)
    }
}
