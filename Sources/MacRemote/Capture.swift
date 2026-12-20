import AppKit
import DesktopCore
import ScreenCaptureKit

struct Display: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let bounds: CGRect
    let width, height: Int

    static func all() -> [Display] {
        NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let mode = CGDisplayCopyDisplayMode(id) else { return nil }
            let bounds = CGDisplayBounds(id)
            let rotate = (mode.pixelWidth > mode.pixelHeight) != (bounds.width > bounds.height)
            return Display(id: id, name: screen.localizedName, bounds: bounds,
                           width: rotate ? mode.pixelHeight : mode.pixelWidth,
                           height: rotate ? mode.pixelWidth : mode.pixelHeight)
        }
    }
    func grid(native: Bool, scale: Double) throws -> Grid {
        let fit = native ? 1 : min(1, 1920 / Double(width), 1080 / Double(height))
        return try Grid(Int((Double(width) * fit * scale).rounded()), Int((Double(height) * fit * scale).rounded()))
    }
}

protocol DisplayCapture: AnyObject {
    var failed: ((String) -> Void)? { get set }
    var authorized: Bool { get }
    @MainActor func start(_ display: Display, grid: Grid) async throws
    func take() -> Sample?
    func stop()
}

// At most one pending sample. Union damage until the encoder consumes it.
final class Capture: NSObject, SCStreamDelegate, SCStreamOutput, DisplayCapture {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "capture", qos: .userInteractive)
    private let samples = SampleBuffer()
    private var discontinuity = true
    var failed: ((String) -> Void)?
    private var stopped = false
    var authorized: Bool { CGPreflightScreenCaptureAccess() }

    @MainActor func start(_ display: Display, grid: Grid) async throws {
        guard !stopped else { return }
        guard authorized || CGRequestScreenCaptureAccess() else {
            throw DesktopError.failed("Enable Screen Recording in System Settings, then reopen Mac Remote.")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !stopped else { return }
        guard let monitor = content.displays.first(where: { $0.displayID == display.id }),
              let app = content.applications.first(where: { $0.processID == ProcessInfo.processInfo.processIdentifier })
        else { throw DesktopError.failed("Display or application unavailable for capture.") }
        let filter = SCContentFilter(display: monitor, excludingApplications: [app], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = grid.width
        config.height = grid.height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = true
        config.capturesAudio = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 3
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        if stopped { try? await stream.stopCapture() }
    }

    func stop() {
        stopped = true
        failed = nil
        stream?.stopCapture { _ in }
        stream = nil
    }

    func take() -> Sample? { samples.take() }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.failed?(error.localizedDescription) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        ingest(sample)
    }

    func ingest(_ sample: CMSampleBuffer) {
        guard sample.isValid else { discontinuity = true; return }
        let attachments = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                           as? [[SCStreamFrameInfo: Any]])?.first
        let status = (attachments?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
        if status == .idle { return }
        if status == .blank || status == .suspended || status == .stopped {
            DispatchQueue.main.async { [weak self] in self?.failed?("Capture suspended or display locked.") }
            return
        }
        guard let buffer = sample.imageBuffer, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              let grid = try? Grid(CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess
        else { discontinuity = true; return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { discontinuity = true; return }
        let pitch = CVPixelBufferGetBytesPerRow(buffer)
        guard pitch >= grid.width * 4 else { discontinuity = true; return }
        var pixels = Data(count: grid.bytes)
        pixels.withUnsafeMutableBytes { destination in
            for row in 0..<grid.height {
                memcpy(destination.baseAddress! + row * grid.width * 4, base + row * pitch, grid.width * 4)
            }
        }
        guard let frame = try? Frame(grid, pixels) else { discontinuity = true; return }
        var dirty: [CGRect]?
        if !discontinuity, status == .complete {
            if let rects = attachments?[.dirtyRects] as? [CGRect] { dirty = rects }
            else if let values = attachments?[.dirtyRects] as? [NSValue] { dirty = values.map(\.rectValue) }
            else if let dictionaries = attachments?[.dirtyRects] as? [[String: Any]] {
                let rects = dictionaries.compactMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
                if rects.count == dictionaries.count { dirty = rects }
            }
        }
        discontinuity = false
        samples.offer(Sample(frame: frame, dirty: dirty, time: ProcessInfo.processInfo.systemUptime))
    }
}
