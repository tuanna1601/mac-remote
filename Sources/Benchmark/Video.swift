import DesktopCore
import Foundation
import VideoToolbox

final class Video {
    private var session: VTCompressionSession!
    private(set) var bytes = 0, frames = 0
    private var failed = false
    private let lock = NSLock()

    init(grid: Grid) throws {
        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        let attrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: grid.width, kCVPixelBufferHeightKey: grid.height, kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        try check(VTCompressionSessionCreate(allocator: nil, width: Int32(grid.width), height: Int32(grid.height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: CommandLine.arguments.contains("--realtime") ? nil : spec, imageBufferAttributes: attrs,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session))
        try check(VTSessionSetProperties(session, propertyDictionary: [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ExpectedFrameRate: 30,
            kVTCompressionPropertyKey_AverageBitRate: 8_000_000,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 60
        ] as CFDictionary))
        try check(VTCompressionSessionPrepareToEncodeFrames(session))
    }
    private func check(_ code: OSStatus, line: Int = #line) throws {
        guard code == noErr else { throw DesktopError.failed("Video.swift line \(line) VideoToolbox status \(code)") }
    }
    func submit(_ frame: Frame, at index: Int) throws {
        guard let pool = VTCompressionSessionGetPixelBufferPool(session) else { throw DesktopError.invalid }
        var buffer: CVPixelBuffer?
        try check(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer))
        guard let buffer else { throw DesktopError.invalid }
        try check(CVPixelBufferLockBaseAddress(buffer, []))
        let width = frame.grid.width * 4
        frame.pixels.withUnsafeBytes { src in
            let dst = CVPixelBufferGetBaseAddress(buffer)!
            for row in 0..<frame.grid.height {
                memcpy(dst + row * CVPixelBufferGetBytesPerRow(buffer), src.baseAddress! + row * width, width)
            }
        }
        try check(CVPixelBufferUnlockBaseAddress(buffer, []))
        try check(VTCompressionSessionEncodeFrame(session, imageBuffer: buffer,
            presentationTimeStamp: CMTime(value: Int64(index), timescale: 30),
            duration: CMTime(value: 1, timescale: 30), frameProperties: nil, infoFlagsOut: nil) {
                [weak self] status, _, sample in
                guard let self else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                guard status == noErr, let sample else { self.failed = true; return }
                self.bytes += CMSampleBufferGetTotalSampleSize(sample)
                self.frames += 1
            })
    }
    func finish() throws {
        try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid))
        guard !failed, frames > 0 else { throw DesktopError.failed("H.264 dropped frames") }
    }
    deinit { if let session { VTCompressionSessionInvalidate(session) } }
}
