import AppKit
import CoreGraphics
import ImageIO
import IOKit.pwr_mgt
import ScreenCaptureKit
import Vision
import VideoToolbox


// Continuous window capture; the loop reads the newest frame instead of requesting a screenshot each pass.
final class FrameStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var frame: (image: CGImage, time: Double)?
    private var failure: Error?
    private var stream: SCStream!

    init(filter: SCContentFilter, config: SCStreamConfiguration) throws {
        super.init()
        stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "fisch.frames"))
    }

    func start() async throws { try await stream.startCapture() }
    func stop() { stream.stopCapture { _ in } }

    // Throws once the stream has died, so the loop stops instead of acting on a stale frame.
    func latest() throws -> (image: CGImage, time: Double)? {
        try lock.withLock {
            if let failure { throw failure }
            return frame
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = buffer.imageBuffer else { return }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        guard let image else { return }
        let time = buffer.presentationTimeStamp.seconds
        lock.withLock { frame = (image, time) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { failure = error }
    }
}
