import DesktopCore
import MetalKit
import SwiftUI

struct Canvas: NSViewRepresentable {
    @ObservedObject var session: Session
    func makeNSView(context: Context) -> DesktopView {
        let view = DesktopView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.session = session
        view.prepare()
        return view
    }
    func updateNSView(_ view: DesktopView, context: Context) {
        if let frame = session.image { view.update(frame, revision: session.revision, tiles: session.changed) }
    }
}

final class DesktopView: MTKView {
    weak var session: Session?
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var texture: MTLTexture?
    private var previous: MTLCommandBuffer?
    private var revision: Int?
    private var area: NSTrackingArea?

    func prepare() {
        isPaused = true
        enableSetNeedsDisplay = true
        colorPixelFormat = .bgra8Unorm
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        clearColor = MTLClearColorMake(0.035, 0.04, 0.055, 1)
        do {
            guard let device, let queue = device.makeCommandQueue() else { throw DesktopError.failed("Metal unavailable.") }
            self.queue = queue
            pipeline = try Self.makePipeline(device: device, pixelFormat: colorPixelFormat)
        } catch {
            DispatchQueue.main.async { [weak self] in self?.session?.stop(error.localizedDescription) }
        }
    }

    static func makePipeline(device: MTLDevice, pixelFormat: MTLPixelFormat) throws -> MTLRenderPipelineState {
        let shader = """
        #include <metal_stdlib>
        using namespace metal;
        struct Vertex { float4 position [[position]]; float2 uv; };
        vertex Vertex desktopVertex(uint id [[vertex_id]]) {
            float2 uv = float2(id & 1, id >> 1);
            return {float4(uv.x * 2 - 1, 1 - uv.y * 2, 0, 1), uv};
        }
        fragment float4 desktop(Vertex in [[stage_in]], texture2d<float> image [[texture(0)]]) {
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            return float4(image.sample(s, in.uv).rgb, 1);
        }
        """
        let library = try device.makeLibrary(source: shader, options: nil)
        guard let vertex = library.makeFunction(name: "desktopVertex"),
              let fragment = library.makeFunction(name: "desktop") else {
            throw DesktopError.failed("Missing desktop shader function.")
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertex
        desc.fragmentFunction = fragment
        desc.colorAttachments[0].pixelFormat = pixelFormat
        return try device.makeRenderPipelineState(descriptor: desc)
    }

    func update(_ frame: Frame, revision: Int, tiles: [Int]) {
        guard self.revision != revision else { return }
        let grid = frame.grid
        var full = self.revision.map { $0 + 1 != revision } ?? true
        previous?.waitUntilCompleted()
        if texture?.width != grid.width || texture?.height != grid.height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                width: grid.width, height: grid.height, mipmapped: false)
            descriptor.storageMode = .shared
            texture = device?.makeTexture(descriptor: descriptor)
            full = true
        }
        guard let texture else { return }
        frame.pixels.withUnsafeBytes { src in
            if full || tiles.count == grid.count {
                texture.replace(region: MTLRegionMake2D(0, 0, grid.width, grid.height), mipmapLevel: 0,
                                withBytes: src.baseAddress!, bytesPerRow: grid.width * 4)
            } else {
                for id in tiles {
                    let (x, y, w, h) = grid.tile(id)
                    texture.replace(region: MTLRegionMake2D(x, y, w, h), mipmapLevel: 0,
                        withBytes: src.baseAddress! + (y * grid.width + x) * 4, bytesPerRow: grid.width * 4)
                }
            }
        }
        self.revision = revision
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let pipeline, let texture, let command = queue?.makeCommandBuffer(),
              let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        let fit = Input.fit(CGSize(width: texture.width, height: texture.height), in: CGRect(origin: .zero, size: drawableSize))
        encoder.setViewport(MTLViewport(originX: fit.minX, originY: fit.minY, width: fit.width,
                                        height: fit.height, znear: 0, zfar: 1))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        if session?.mode == .viewer, let revision {
            drawable.addPresentedHandler { [weak session] frame in
                guard frame.presentedTime > 0 else { return }
                DispatchQueue.main.async { [weak session] in session?.presented(revision) }
            }
        }
        command.present(drawable)
        command.commit()
        previous = command
    }

    override var acceptsFirstResponder: Bool { session?.canSend == true }
    override func resignFirstResponder() -> Bool { session?.release(); return true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved],
                                  owner: self, userInfo: nil)
        area = next
        addTrackingArea(next)
    }

    private func pointer(_ event: NSEvent, _ kind: Input.Kind) {
        guard let texture, session?.canSend == true else { return }
        let fit = Input.fit(CGSize(width: texture.width, height: texture.height), in: bounds)
        let p = convert(event.locationInWindow, from: nil)
        guard fit.width > 0, fit.height > 0, fit.contains(p) || kind == .up else { return }
        if kind == .down { window?.makeFirstResponder(self) }
        let scroll = kind == .scroll
        let factor = scroll && !event.hasPreciseScrollingDeltas ? 12.0 : 1.0
        session?.send(Input(kind, x: max(0, min(1, (p.x - fit.minX) / fit.width)),
                            y: max(0, min(1, (fit.maxY - p.y) / fit.height)),
                            code: kind == .up || kind == .down ? event.buttonNumber : 0,
                            dx: scroll ? Int(event.scrollingDeltaX * factor) : 0,
                            dy: scroll ? Int(event.scrollingDeltaY * factor) : 0,
                            clicks: kind == .down || kind == .up ? min(3, max(1, event.clickCount)) : 1,
                            flags: UInt64(event.modifierFlags.rawValue)))
    }
    override func mouseMoved(with event: NSEvent) { pointer(event, .move) }
    override func mouseDragged(with event: NSEvent) { pointer(event, .move) }
    override func rightMouseDragged(with event: NSEvent) { pointer(event, .move) }
    override func otherMouseDragged(with event: NSEvent) { pointer(event, .move) }
    override func mouseDown(with event: NSEvent) { pointer(event, .down) }
    override func rightMouseDown(with event: NSEvent) { pointer(event, .down) }
    override func otherMouseDown(with event: NSEvent) { pointer(event, .down) }
    override func mouseUp(with event: NSEvent) { pointer(event, .up) }
    override func rightMouseUp(with event: NSEvent) { pointer(event, .up) }
    override func otherMouseUp(with event: NSEvent) { pointer(event, .up) }
    override func scrollWheel(with event: NSEvent) { pointer(event, .scroll) }
    private func key(_ event: NSEvent, _ kind: Input.Kind) {
        session?.send(Input(kind, code: Int(event.keyCode), flags: UInt64(event.modifierFlags.rawValue)))
    }
    override func keyDown(with event: NSEvent) { key(event, .keyDown) }
    override func keyUp(with event: NSEvent) { key(event, .keyUp) }
    override func flagsChanged(with event: NSEvent) { key(event, .flags) }
}
