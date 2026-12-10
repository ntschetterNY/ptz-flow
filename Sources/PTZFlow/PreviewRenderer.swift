import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import PTZFlowCore
import SwiftUI
import VideoToolbox

/// Shows NDI frames on screen the way a video player does, without going through SwiftUI or the main thread.
///
/// The old preview turned every frame into a CGImage, hopped to the main thread, and asked SwiftUI to redraw an
/// Image, while dropping any frame that came less than 1/30 s after the last one. Network timing is uneven, so
/// that dropped a different, random set of frames each second, and anything else busy on the main thread delayed
/// the rest. The result was a jumpy picture.
///
/// Now each frame is copied into a GPU-ready pixel buffer on the receive thread and handed to an
/// AVSampleBufferDisplayLayer, the same Core Animation path Apple uses for video playback. Each frame is stamped
/// with the time it should appear (see `FramePacer`), and the layer shows it on the display's own refresh, so every
/// frame is shown, evenly spaced, even while the rest of the app is busy.
final class PreviewRenderer: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    private let lock = NSLock()
    private var pacer = FramePacer()
    private var pool: CVPixelBufferPool?
    private var poolSize = (width: 0, height: 0)
    private var format: CMVideoFormatDescription?
    private var latest: CVPixelBuffer?
    private let hostClock = CMClockGetHostTimeClock()

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: hostClock, timebaseOut: &timebase)
        if let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(hostClock))
            CMTimebaseSetRate(timebase, rate: 1)
            layer.controlTimebase = timebase
        }
    }

    /// Called on the NDI receive thread. Returns the frame's pixel buffer (for tracking), or nil if it couldn't copy it.
    @discardableResult
    func show(_ frame: NDIVideoFrame) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard let buffer = copy(frame) else { return nil }
        latest = buffer

        let now = CMClockGetTime(hostClock).seconds
        let at = pacer.presentationTime(source: frame.timestamp, arrival: now)
        let duration = frame.frameRate.map { CMTime(seconds: 1 / $0, preferredTimescale: 600_000) } ?? .invalid
        guard let sample = sampleBuffer(buffer, at: CMTime(seconds: at, preferredTimescale: 1_000_000_000), duration: duration) else {
            return buffer
        }
        if at <= now, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        renderer.enqueue(sample)
        return buffer
    }

    /// The newest frame as a picture (for preset thumbnails).
    func snapshot() -> CGImage? {
        lock.lock()
        let buffer = latest
        lock.unlock()
        guard let buffer else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image
    }

    /// Clears the picture and starts timing afresh (new source or stream).
    func reset() {
        lock.lock()
        pacer.reset()
        latest = nil
        lock.unlock()
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    private func copy(_ frame: NDIVideoFrame) -> CVPixelBuffer? {
        if pool == nil || poolSize != (frame.width, frame.height) {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: frame.width,
                kCVPixelBufferHeightKey: frame.height,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            var newPool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, [kCVPixelBufferPoolMinimumBufferCountKey: 6] as CFDictionary,
                                    attributes as CFDictionary, &newPool)
            pool = newPool
            poolSize = (frame.width, frame.height)
            format = nil
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess, let buffer = out else {
            return nil
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let dest = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let destStride = CVPixelBufferGetBytesPerRow(buffer)
        let rowBytes = frame.width * 4
        if destStride == frame.stride {
            memcpy(dest, frame.data, frame.stride * frame.height)
        } else {
            for row in 0..<frame.height {
                memcpy(dest + row * destStride, frame.data + row * frame.stride, rowBytes)
            }
        }
        // NDI video is HD video: tag it as Rec. 709 so colours match Ecamm's.
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return buffer
    }

    private func sampleBuffer(_ buffer: CVPixelBuffer, at time: CMTime, duration: CMTime) -> CMSampleBuffer? {
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: buffer) {
            var desc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &desc)
            format = desc
        }
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                 formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample
    }
}

/// Hosts the renderer's video layer in SwiftUI.
struct VideoLayerView: NSViewRepresentable {
    let renderer: PreviewRenderer

    func makeNSView(context: Context) -> LayerHostView {
        let view = LayerHostView()
        view.host(renderer.layer)
        return view
    }

    func updateNSView(_ view: LayerHostView, context: Context) {
        view.host(renderer.layer)
    }

    final class LayerHostView: NSView {
        private var hosted: CALayer?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        func host(_ video: CALayer) {
            guard hosted !== video || video.superlayer !== layer else { return }
            video.removeFromSuperlayer()
            layer?.addSublayer(video)
            hosted = video
            needsLayout = true
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.frame = bounds
            CATransaction.commit()
        }

        // Let clicks fall through to SwiftUI's tap gesture on top.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
