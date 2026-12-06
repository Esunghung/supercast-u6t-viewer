import AVFoundation
import AppKit
import CoreMedia
import CoreVideo
import SwiftUI

/// Live preview without a CPU colour conversion: YUY2 frames are wrapped in
/// CVPixelBuffers ('yuvs') and handed to an AVSampleBufferDisplayLayer, which
/// converts, colour-manages (BT.709/601 tags) and scales on the GPU.
///
/// The old path (YUY2 → RGBA on the CPU → NSImage → SwiftUI at 60 fps) cost enough
/// CPU and memory traffic that after ~10 s the capture threads fell behind the USB
/// stream and lost frames.
final class PreviewSink: @unchecked Sendable {
    let layer: AVSampleBufferDisplayLayer = {
        let l = AVSampleBufferDisplayLayer()
        l.videoGravity = .resizeAspect
        l.backgroundColor = NSColor.black.cgColor
        return l
    }()

    private let lock = NSLock()
    private var pool: CVPixelBufferPool?
    private var format: CMVideoFormatDescription?
    private var width = 0
    private var height = 0

    /// Called on the capture drain thread. `buf` = `width*2` bytes per line YUY2.
    func push(_ buf: UnsafeRawBufferPointer, width w: Int, height h: Int) {
        let renderer = layer.sampleBufferRenderer
        // Display can't keep up (window hidden / GPU busy): skip, never block capture.
        guard renderer.isReadyForMoreMediaData else { return }

        lock.lock()
        if w != width || h != height || pool == nil {
            width = w
            height = h
            format = nil
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_422YpCbCr8_yuvs,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary,
                                    attrs as CFDictionary, &pool)
        }
        let pool = self.pool
        lock.unlock()
        guard let pool else { return }

        var pbOut: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey: 6] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux, &pbOut) == kCVReturnSuccess,
              let pb = pbOut else { return }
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
        let hd = h >= 720
        let tags: [CFString: CFString] = [
            kCVImageBufferColorPrimariesKey: hd ? kCVImageBufferColorPrimaries_ITU_R_709_2
                : kCVImageBufferColorPrimaries_SMPTE_C,
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCVImageBufferYCbCrMatrixKey: hd ? kCVImageBufferYCbCrMatrix_ITU_R_709_2
                : kCVImageBufferYCbCrMatrix_ITU_R_601_4,
        ]
        CVBufferSetAttachments(pb, tags as CFDictionary, .shouldPropagate)

        lock.lock()
        if format == nil {
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &format)
        }
        let fmt = format
        lock.unlock()
        guard let fmt else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sbOut: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: pb, formatDescription: fmt,
            sampleTiming: &timing, sampleBufferOut: &sbOut
        ) == noErr, let sb = sbOut else { return }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sb)
    }

    /// Clear the picture (capture stopped).
    func clear() {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }
}

/// SwiftUI host for `PreviewSink.layer`.
struct PreviewView: NSViewRepresentable {
    let sink: PreviewSink

    func makeNSView(context: Context) -> NSView {
        let view = LayerHostView()
        view.wantsLayer = true
        view.layer = CALayer()
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.addSublayer(sink.layer)
        view.hosted = sink.layer
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class LayerHostView: NSView {
        weak var hosted: CALayer?
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.frame = bounds
            CATransaction.commit()
        }
    }
}
