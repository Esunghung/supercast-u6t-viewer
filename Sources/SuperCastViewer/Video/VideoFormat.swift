import Foundation

/// Capture / assemble geometry. USB line-pair size follows FPGA **stride** (Opus frame_regs).
struct VideoGeometry: Equatable, Sendable {
    var width: Int
    /// Lines per field (SiI DE height; 1080i → 540).
    var height: Int
    /// On-wire pixels per line (reg14 low). 720p = 1288.
    var stride: Int
    var hbegin: Int
    var vbegin: Int
    var interlaced: Bool

    var bytesPerPixel: Int { 2 }
    var bytesPerLine: Int { stride * bytesPerPixel }
    /// Two on-wire lines per URB = 4 * stride.
    var linePairBytes: Int { 4 * stride }
    var pairsPerFrame: Int { height / 2 }
    var frameBytes: Int { width * height * bytesPerPixel }
    var displayHeight: Int { interlaced ? height * 2 : height }

    var reg13: UInt32 { UInt32((vbegin << 20) | height) }
    var reg14: UInt32 { UInt32((hbegin << 20) | stride) }

    var label: String {
        interlaced ? "\(width)×\(height * 2)i" : "\(width)×\(height)"
    }
}

enum CaptureResolution: String, CaseIterable, Identifiable, Sendable {
    case auto = "Auto Detect"
    case p1080 = "1920×1080"
    case p720 = "1280×720"
    case p480 = "720×480"
    case p576 = "720×576"
    case vga = "640×480"

    var id: String { rawValue }

    var forcedSize: (w: Int, h: Int)? {
        switch self {
        case .auto: return nil
        case .p1080: return (1920, 1080)
        case .p720: return (1280, 720)
        case .p480: return (720, 480)
        case .p576: return (720, 576)
        case .vga: return (640, 480)
        }
    }
}

enum VideoFormatBuilder {
    /// Opus `frame_regs` / driver 0x173dc from SiI DE + porches.
    static func geometry(
        depix: Int,
        delines: Int,
        hbegin: Int,
        vbegin: Int,
        pixelRepeat: Bool,
        interlaced: Bool
    ) throws -> VideoGeometry {
        let w = pixelRepeat ? depix >> 1 : depix
        let h = delines
        let hb = hbegin
        let vb = vbegin
        let width: Int
        let lines: Int
        let stride: Int
        let vbeg: Int

        if h == 0xF0 || h == 0x120 {
            lines = h
            width = w
            stride = (w + 7) & ~7
            vbeg = vb + 1
        } else if w == 0x280 && h == 0x1E0 {
            lines = h; width = 0x280; stride = 0x280; vbeg = vb
        } else if w == 0x2D0 && (h == 0x1E0 || h == 0x240) {
            lines = h; width = 0x2D0; stride = 0x2D0; vbeg = vb
        } else if w == 0x500 && h == 0x2D0 {
            // 1280×720 — stride 0x508 = 8 px pad per line (Opus)
            lines = h; width = 0x500; stride = 0x508; vbeg = vb
        } else if w == 0x780 && h == 0x21C {
            // 1080i field 1920×540, stride 0x788
            lines = h; width = 0x780; stride = 0x788; vbeg = vb + 1
        } else if (w == 0x780 && (h == 0x438 || h == 0x4B0)) || (w == 0x640 && h == 0x4B0) {
            lines = h; width = w; stride = w; vbeg = vb
        } else if w == 0x800 && h == 0x438 {
            lines = h; width = 0x800; stride = 0x808; vbeg = vb
        } else if h > 0xC8 {
            lines = h; width = w; stride = (w + 0xF) & ~7; vbeg = vb
        } else {
            throw USBError.proto("지원하지 않는 입력 타이밍 \(w)×\(h)")
        }

        let laced = interlaced || (w == 0x780 && h == 0x21C)
        return VideoGeometry(
            width: width,
            height: lines,
            stride: stride,
            hbegin: (16 ... 400).contains(hb) ? hb : defaultHBegin(width: width),
            vbegin: (1 ... 80).contains(vbeg) ? vbeg : 41,
            interlaced: laced
        )
    }

    static func matches(_ geo: VideoGeometry, forced: (w: Int, h: Int)) -> Bool {
        abs(geo.width - forced.w) <= 8 && abs(geo.height - forced.h) <= 8
    }

    private static func defaultHBegin(width: Int) -> Int {
        switch width {
        case 1920: return 148
        case 1280: return 110
        case 720: return 16
        default: return 48
        }
    }
}
