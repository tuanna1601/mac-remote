@testable import MacRemote
import Metal
import XCTest

final class CanvasTests: XCTestCase {
    @MainActor
    func testDesktopShadersCompileAndLink() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available.")
        }
        _ = try DesktopView.makePipeline(device: device, pixelFormat: .bgra8Unorm)
    }
}
