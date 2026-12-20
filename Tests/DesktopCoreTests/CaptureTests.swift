import CoreMedia
import CoreVideo
import DesktopCore
@testable import MacRemote
import ScreenCaptureKit
import XCTest

final class CaptureTests: XCTestCase {
    // Exercise the real sample reader without asking macOS to record a screen.
    private func sample(width: Int = 65, height: Int = 67, value: UInt8 = 0,
                        status: SCFrameStatus? = .complete, dirty: [CGRect]? = nil) throws -> CMSampleBuffer {
        var storage: CVPixelBuffer?
        let attrs = [kCVPixelBufferBytesPerRowAlignmentKey: 256] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &storage), kCVReturnSuccess)
        let buffer = try XCTUnwrap(storage)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        let pitch = CVPixelBufferGetBytesPerRow(buffer)
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        memset(base, 0xaa, pitch * height)
        for row in 0..<height { memset(base + row * pitch, 0, width * 4) }
        base.storeBytes(of: value, toByteOffset: (height - 1) * pitch + width * 4 - 1, as: UInt8.self)
        XCTAssertEqual(CVPixelBufferUnlockBaseAddress(buffer, []), kCVReturnSuccess)
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                                   formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        let description = try XCTUnwrap(format)
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &result), noErr)
        let sample = try XCTUnwrap(result)
        if let status {
            let list = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true))
            let metadata = try XCTUnwrap((list as NSArray).firstObject as? NSMutableDictionary)
            metadata[SCStreamFrameInfo.status.rawValue] = status.rawValue
            if let dirty { metadata[SCStreamFrameInfo.dirtyRects.rawValue] = dirty.map { NSValue(rect: $0) } }
        }
        return sample
    }

    func testCapturePitchIdleDamageAndResize() throws {
        let capture = Capture()
        var encoder = TileEncoder(), decoder = TileDecoder()
        let edge = CGRect(x: 64, y: 66, width: 1, height: 1)
        capture.ingest(try sample(dirty: [edge]))
        let first = try XCTUnwrap(capture.take())
        XCTAssertNil(first.dirty)
        XCTAssertEqual(first.frame.pixels, Data(count: 65 * 67 * 4))
        try decoder.apply(XCTUnwrap(encoder.encode(first.frame, dirty: first.dirty)).packet)

        capture.ingest(try sample(status: .idle))
        XCTAssertNil(capture.take())
        capture.ingest(try sample(value: 15, dirty: [edge, edge]))
        let update = try XCTUnwrap(capture.take())
        XCTAssertEqual(update.dirty, [edge, edge])
        let batch = try XCTUnwrap(encoder.encode(update.frame, dirty: update.dirty))
        XCTAssertEqual(batch.tiles, 1)
        XCTAssertFalse(batch.baseline)
        var expected = Data(count: 65 * 67 * 4)
        expected[expected.count - 1] = 15
        XCTAssertEqual(try decoder.apply(batch.packet).pixels, expected)

        capture.ingest(try sample(width: 130, height: 134, value: 8, status: nil))
        let resized = try XCTUnwrap(capture.take())
        XCTAssertNil(resized.dirty)
        let full = try XCTUnwrap(encoder.encode(resized.frame, dirty: resized.dirty))
        XCTAssertTrue(full.baseline)
        XCTAssertEqual(try decoder.apply(full.packet).pixels, resized.frame.pixels)
    }
}
