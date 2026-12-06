import Foundation

/// RoseReg 0x26 bit1 — McCmd 55/53 (`HW_setAudioInput`).
enum AudioInputSource: String, CaseIterable, Identifiable, Sendable {
    case hdmi = "HDMI 오디오"
    case line = "아날로그 LINE"

    var id: String { rawValue }

    /// MIS_SEL bit1: 0 = HDMI, 1 = LINE (component/RCA).
    var misBit1: Bool { self == .line }
}

enum SC {
    static let vid: UInt16 = 0x04B4
    static let pid: UInt16 = 0x00F6

    static let epVideo: UInt8 = 0x81
    static let epAudio: UInt8 = 0x83
    static let epEvt: UInt8 = 0x84
    static let epMcIn: UInt8 = 0x85
    static let epMcOut: UInt8 = 0x05
    static let epReg: UInt8 = 0x06
    static let epLog: UInt8 = 0x88

    /// Pipe reset order from Windows InitDevice (skip log pipe handled separately).
    static let pipeResetOrder: [UInt8] = [
        epVideo, epAudio, epEvt, epMcIn, epMcOut, 0x86, epReg,
    ]

    static let sii0: UInt8 = 0x60
    static let sii1: UInt8 = 0x68

    /// Max 1080p line-pair (legacy smoke threshold). Real size = VideoGeometry.linePairBytes.
    static let urbLinePair = 7680
    /// Device completes at line-pair (7680/7688); buffer ≥7688 and multiple of 1024.
    static let videoUrbSize = 0x3400 // 13312
    static let videoUrbCount = 192

    /// EP 0x83 audio — with MC_START_AUDIO p1:p2 = 0x0780 the FPGA sends one
    /// 1920 B transfer per 10 ms (48 kHz S16LE stereo, 191.8 KB/s measured).
    /// 2048 = multiple of wMaxPacketSize ≥ 1920; 16 posted = 160 ms of slack.
    static let audioUrbSize = 2048
    static let audioUrbCount = 16
}
