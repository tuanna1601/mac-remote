import XCTest
import CoreGraphics
import DesktopCore

final class TilesTests: XCTestCase {
    func testClipAndDeduplicate() throws {
        let grid = try Grid(129, 65)
        let dirty = CGRect(x: 63.9, y: 63.9, width: 1, height: 1)
        XCTAssertEqual(grid.tiles([dirty, dirty, CGRect(x: -30, y: -5, width: 50, height: 8),
                                   CGRect(x: 128, y: 64, width: 120, height: 90)]), IndexSet([0, 1, 3, 4, 5]))
        XCTAssertTrue(grid.tiles([.null, .zero, CGRect(x: -100, y: 0, width: 20, height: 10)]).isEmpty)
    }

    func testContinuityIdleRetinaResize() throws {
        var enc = TileEncoder(), dec = TileDecoder()
        for (width, height) in [(129, 65), (258, 130), (3840, 2160), (1024, 768)] {
            let grid = try Grid(width, height)
            var bytes = Data(repeating: 42, count: grid.bytes)
            let initial = try Frame(grid, bytes)
            let baseline = try XCTUnwrap(enc.encode(initial, dirty: []))
            XCTAssertTrue(baseline.baseline)
            XCTAssertEqual(try dec.apply(baseline.packet).pixels, bytes)
            XCTAssertNil(try enc.encode(initial, dirty: [CGRect(x: 0, y: 0, width: width, height: height)]))
            bytes[grid.bytes - 1] = 98
            let edge = CGRect(x: width - 1, y: height - 1, width: 1, height: 1)
            let delta = try XCTUnwrap(enc.encode(Frame(grid, bytes), dirty: [edge, edge]))
            XCTAssertEqual(delta.tiles, 1)
            XCTAssertEqual(try dec.apply(delta.packet).pixels, bytes)
            let fallback = try XCTUnwrap(enc.encode(Frame(grid, bytes), dirty: nil))
            XCTAssertTrue(fallback.baseline)
            XCTAssertEqual(try dec.apply(fallback.packet).pixels, bytes)
        }
    }

    func testMissingRegionAndSequenceRecovery() throws {
        let grid = try Grid(99, 89)
        var bytes = Data(count: grid.bytes)
        var enc = TileEncoder(), dec = TileDecoder()
        let rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        func next(_ dirty: [CGRect]?) throws -> Update {
            try XCTUnwrap(enc.encode(Frame(grid, bytes), dirty: dirty))
        }
        try dec.apply(next(nil).packet)
        bytes[0] = 33
        bytes[grid.bytes - 2] = 15
        let recovered = try next([rect])
        XCTAssertTrue(recovered.baseline)
        XCTAssertEqual(enc.metadataMisses, 1)
        XCTAssertEqual(try dec.apply(recovered.packet).pixels, bytes)
        bytes[0] = 44
        _ = try next([rect])
        bytes[0] = 99
        let gap = try next([rect])
        XCTAssertThrowsError(try dec.apply(gap.packet)) { error in
            guard case DesktopError.needBaseline = error else { return XCTFail() }
        }
        XCTAssertNil(dec.image)
        XCTAssertEqual(try dec.apply(next(nil).packet).pixels, bytes)
    }

    func testMalformedBatchIsAtomic() throws {
        let grid = try Grid(65, 65)
        let frame = try Frame(grid, Data(count: grid.bytes))
        var enc = TileEncoder(), dec = TileDecoder()
        try dec.apply(XCTUnwrap(enc.encode(frame, dirty: nil)).packet)
        let good = try XCTUnwrap(enc.encode(frame, dirty: nil)).packet
        for index in [0, 12, 16, 20, 24, 28, 32, 36] {
            var corrupt = good
            corrupt[index] = 255
            XCTAssertThrowsError(try dec.apply(corrupt))
            XCTAssertEqual(dec.image?.pixels, frame.pixels)
            XCTAssertEqual(dec.generation, 1)
        }
        var duplicate = good
        duplicate[39] = 0
        XCTAssertThrowsError(try dec.apply(duplicate))
        for n in 0..<min(50, good.count) { XCTAssertThrowsError(try dec.apply(Data(good.prefix(n)))) }
        XCTAssertThrowsError(try dec.apply(Data(good.dropLast(4))))
        XCTAssertEqual(try dec.apply(good).pixels, frame.pixels)
        XCTAssertThrowsError(try dec.apply(good))
        XCTAssertThrowsError(try Grid(8192, 8192))
        XCTAssertThrowsError(try Grid(0, 2))
    }

    func testRawSinglePixel() throws {
        var enc = TileEncoder(), dec = TileDecoder()
        let frame = try Frame(Grid(1, 1), Data([0, 255, 128, 4]))
        let batch = try XCTUnwrap(enc.encode(frame, dirty: []))
        XCTAssertEqual(try batch.packet.word(28), 0)
        XCTAssertEqual(try frame.differences(from: dec.apply(batch.packet)), 0)
    }

    func testCongestionAndRecovery() {
        var rate = Pacing()
        rate.budget = 2
        XCTAssertEqual(rate.interval(bytes: 250_000), 1)
        for _ in 0..<6 { rate.observe(bytes: 250_000, delay: 1, rtt: 0.1) }
        XCTAssertEqual(rate.fps, 8)
        XCTAssertEqual(rate.scale, 1)
        for _ in 0..<6 { rate.observe(bytes: 250_000, delay: 1, rtt: 0.1) }
        XCTAssertEqual(rate.scale, 0.5)
        for _ in 0..<90 { rate.observe(bytes: 1024, delay: 0.11, rtt: 0.1) }
        XCTAssertEqual(rate.scale, 0.75)
        for step in 1...120 {
            rate.observe(bytes: 1024, delay: step % 14 == 0 ? 0.25 : 0.11, rtt: 0.1)
        }
        XCTAssertEqual(rate.scale, 1)
    }

    func testQuietRecoveryRespectsScaleAndHeldInput() {
        var rate = Pacing()
        XCTAssertFalse(rate.recoverIdleScale(quietFor: 30))
        for _ in 0..<12 {
            rate.observe(bytes: 250_000, delay: 1, rtt: 0.1, allowRescale: false)
        }
        XCTAssertEqual(rate.fps, 8)
        XCTAssertEqual(rate.scale, 1)
        for _ in 0..<6 { rate.observe(bytes: 250_000, delay: 1, rtt: 0.1) }
        XCTAssertEqual(rate.scale, 0.5)
        for _ in 0..<90 {
            rate.observe(bytes: 1024, delay: 0.11, rtt: 0.1, allowRescale: false)
        }
        XCTAssertEqual(rate.scale, 0.5)
        XCTAssertFalse(rate.recoverIdleScale(quietFor: 1.99))
        XCTAssertTrue(rate.recoverIdleScale(quietFor: 2))
        XCTAssertEqual(rate.scale, 0.75)
        XCTAssertTrue(rate.recoverIdleScale(quietFor: 2))
        XCTAssertEqual(rate.scale, 1)
        XCTAssertFalse(rate.recoverIdleScale(quietFor: 60))
    }

    func testBackpressureAndDiscontinuity() throws {
        let queue = SampleBuffer()
        let grid = try Grid(129, 129)
        var pixels = Data(count: grid.bytes)
        var encoder = TileEncoder(), decoder = TileDecoder()
        let initial = try Frame(grid, pixels)
        try decoder.apply(XCTUnwrap(encoder.encode(initial, dirty: nil)).packet)
        for (tick, x) in [1, 65, 128].enumerated() {
            pixels[x * 4] = 88
            queue.offer(Sample(frame: try Frame(grid, pixels), dirty: [CGRect(x: x, y: 0, width: 1, height: 1)],
                               time: Double(tick)))
        }
        let sample = try XCTUnwrap(queue.take())
        XCTAssertNil(queue.take())
        XCTAssertEqual(sample.time, 2)
        let batch = try XCTUnwrap(encoder.encode(sample.frame, dirty: sample.dirty))
        XCTAssertEqual(batch.tiles, 3)
        XCTAssertFalse(batch.baseline)
        XCTAssertEqual(try decoder.apply(batch.packet).pixels, pixels)
        queue.offer(Sample(frame: initial, dirty: nil, time: 3))
        queue.offer(Sample(frame: initial, dirty: [], time: 4))
        XCTAssertNil(try XCTUnwrap(queue.take()).dirty)
    }

    func testInputAndFraming() throws {
        let fit = Input.fit(CGSize(width: 1920, height: 1080), in: CGRect(x: 0, y: 0, width: 800, height: 600))
        XCTAssertEqual(fit, CGRect(x: 0, y: 75, width: 800, height: 450))
        let bounds = CGRect(x: -1920, y: 200, width: 1920, height: 1080)
        XCTAssertEqual(Input(.move, x: 0.5, y: 0.5).point(in: bounds), CGPoint(x: -960, y: 740))
        XCTAssertFalse(Input(.down, code: 6).valid)
        XCTAssertFalse(Input(.move, x: .nan).valid)
        XCTAssertFalse(Message.image.permits(Update.limit + 1))
        XCTAssertFalse(Message.input.permits(1025))
        XCTAssertFalse(Message.bind.permits(31))
        XCTAssertThrowsError(try TLS.client("AB"))
        XCTAssertNoThrow(try TLS.client(String(repeating: "A1", count: 32)))
        XCTAssertNoThrow(try Address.resolve("100.100.0.5"))
        XCTAssertNoThrow(try Address.resolve("192.168.2.4"))
        XCTAssertNoThrow(try Address.resolve("fd7a:115c:a1e0::12"))
        XCTAssertThrowsError(try Address.resolve("203.0.113.20"))
        XCTAssertThrowsError(try Address.resolve("2001:db8::99"))
    }
}
