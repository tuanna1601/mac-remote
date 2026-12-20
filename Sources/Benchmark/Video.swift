import DesktopCore
import Foundation
import VideoToolbox

// Compression can call back from another thread. Each submission drains through
// its own timestamp before starting the next frame.
private final class Output<T> {
    private let lock = NSLock()
    private var result: Result<T, Error>?

    func record(_ value: T?, status: OSStatus, dropped: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if result != nil {
            result = .failure(DesktopError.failed("Duplicate H.264 frame"))
        } else if let value, status == noErr, !dropped {
            result = .success(value)
        } else {
            result = .failure(DesktopError.failed("H.264 frame failed or dropped (status \(status))"))
        }
    }

    func get() throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let result else { throw DesktopError.failed("Missing H.264 frame") }
        return try result.get()
    }
}

final class Video {
    private var session: VTCompressionSession!
    private var decoder: VTDecompressionSession?
    private(set) var bytes = 0, frames = 0
    private(set) var encodeSeconds = 0.0, decodeSeconds = 0.0
    private(set) var roundTrips = [Double]()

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
        let start = ProcessInfo.processInfo.systemUptime
        guard let pool = VTCompressionSessionGetPixelBufferPool(session) else { throw DesktopError.invalid }
        var buffer: CVPixelBuffer?
        try check(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer))
        let width = frame.grid.width * 4
        guard let buffer, CVPixelBufferGetWidth(buffer) == frame.grid.width,
              CVPixelBufferGetHeight(buffer) == frame.grid.height,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetBytesPerRow(buffer) >= width else {
            throw DesktopError.failed("Unexpected H.264 encoder buffer layout")
        }
        try check(CVPixelBufferLockBaseAddress(buffer, []))
        guard let dst = CVPixelBufferGetBaseAddress(buffer) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            throw DesktopError.failed("Cannot map H.264 encoder buffer")
        }
        frame.pixels.withUnsafeBytes { src in
            for row in 0..<frame.grid.height {
                memcpy(dst + row * CVPixelBufferGetBytesPerRow(buffer), src.baseAddress! + row * width, width)
            }
        }
        try check(CVPixelBufferUnlockBaseAddress(buffer, []))
        let stamp = CMTime(value: Int64(index), timescale: 30)
        let encoded = Output<CMSampleBuffer>()
        try check(VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: stamp,
            duration: CMTime(value: 1, timescale: 30), frameProperties: nil, infoFlagsOut: nil) {
                status, flags, sample in
                encoded.record(sample, status: status, dropped: flags.contains(.frameDropped))
            })
        try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: stamp))
        let sample = try encoded.get()
        guard sample.presentationTimeStamp == stamp, sample.numSamples == 1,
              sample.totalSampleSize > 0, let format = sample.formatDescription else {
            throw DesktopError.failed("Unexpected H.264 sample at frame \(index)")
        }
        let encodedAt = ProcessInfo.processInfo.systemUptime
        if decoder == nil {
            let attrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary
            try check(VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
                decoderSpecification: nil, imageBufferAttributes: attrs, outputCallback: nil,
                decompressionSessionOut: &decoder))
        }
        guard let decoder else { throw DesktopError.failed("Missing H.264 decoder") }
        let decoded = Output<CVPixelBuffer>()
        // Empty flags require synchronous output, with no temporal buffering.
        try check(VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            status, flags, image, pts, _ in
            decoded.record(image, status: status, dropped: flags.contains(.frameDropped) || pts != stamp)
        })
        let image = try decoded.get()
        guard CVPixelBufferGetWidth(image) == frame.grid.width, CVPixelBufferGetHeight(image) == frame.grid.height,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA else {
            throw DesktopError.failed("Unexpected decoded H.264 image format")
        }
        let end = ProcessInfo.processInfo.systemUptime
        encodeSeconds += encodedAt - start
        decodeSeconds += end - encodedAt
        roundTrips.append(end - start)
        bytes += sample.totalSampleSize
        frames += 1
    }
    deinit {
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        if let session { VTCompressionSessionInvalidate(session) }
    }
}
