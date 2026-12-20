import CoreGraphics
import Compression
import Foundation

package enum DesktopError: Error, LocalizedError {
    case invalid, needBaseline, unsupportedSize, failed(String)
    package var errorDescription: String? {
        switch self {
        case .invalid: return "Invalid desktop message."
        case .needBaseline: return "Waiting for a fresh image."
        case .unsupportedSize: return "Unsupported display size. Try 1080p."
        case .failed(let message): return message
        }
    }
}

package struct Grid: Equatable {
    package static let side = 64
    package static let maxPixels = 24 * 1024 * 1024
    package let width, height: Int
    package init(_ width: Int, _ height: Int) throws {
        guard (1...8192).contains(width), (1...8192).contains(height),
              width * height <= Self.maxPixels else { throw DesktopError.unsupportedSize }
        self.width = width
        self.height = height
    }
    package var bytes: Int { width * height * 4 }
    var columns: Int { (width + 63) / 64 }
    package var count: Int { columns * ((height + 63) / 64) }
    package func tile(_ id: Int) -> (x: Int, y: Int, w: Int, h: Int) {
        let x = (id % columns) * 64, y = (id / columns) * 64
        return (x, y, min(64, width - x), min(64, height - y))
    }

    // ScreenCaptureKit dirty rectangles use output pixels. Round outward at fractional edges.
    package func tiles(_ rects: [CGRect]) -> IndexSet {
        var result = IndexSet()
        for rect in rects {
            let r = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard !r.isEmpty, !r.isInfinite, !r.isNull else { continue }
            for row in (Int(r.minY) / 64)...((Int(ceil(r.maxY)) - 1) / 64) {
                let offset = row * columns
                result.insert(integersIn: (offset + Int(r.minX) / 64)...(offset + (Int(ceil(r.maxX)) - 1) / 64))
            }
        }
        return result
    }
}

package struct Frame {
    package let grid: Grid
    package let pixels: Data
    package init(_ grid: Grid, _ pixels: Data) throws {
        guard pixels.count == grid.bytes else { throw DesktopError.invalid }
        self.grid = grid
        self.pixels = pixels
    }
    package func differences(from other: Frame) throws -> Int {
        guard grid == other.grid else { throw DesktopError.invalid }
        if pixels == other.pixels { return 0 }
        return pixels.withUnsafeBytes { a in
            other.pixels.withUnsafeBytes { b in
                var count = 0
                for i in stride(from: 0, to: grid.bytes, by: 4) {
                    if a.loadUnaligned(fromByteOffset: i, as: UInt32.self) != b.loadUnaligned(fromByteOffset: i, as: UInt32.self) {
                        count += 1
                    }
                }
                return count
            }
        }
    }
}

extension Data {
    package mutating func put(_ value: UInt32) {
        var word = value.bigEndian
        Swift.withUnsafeBytes(of: &word) { append(contentsOf: $0) }
    }
    package func word(_ offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= count - 4 else { throw DesktopError.invalid }
        return withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian }
    }
}

package struct Update {
    package static let limit = Grid.maxPixels * 4 + 512 * 1024
    package let packet: Data
    package let generation, sequence: UInt32
    package let tiles: Int
    package var baseline: Bool { sequence == 0 }
}

// Eight big-endian words, sorted tile indices, then one packed LZFSE or raw payload.
// A complete source snapshot is retained until replaced. It can safely subsume skipped samples.
package struct TileEncoder {
    package init() {}
    private var previous: Frame?
    private var generation: UInt32 = 0, sequence: UInt32 = 0
    package private(set) var metadataMisses = 0

    package mutating func encode(_ frame: Frame, dirty: [CGRect]?) throws -> Update? {
        let grid = frame.grid
        var baseline = previous?.grid != grid || dirty == nil || sequence == UInt32.max
        var changed = IndexSet()
        if let previous, !baseline, let dirty {
            let candidates = grid.tiles(dirty)
            // Verify untouched rows too. This catches lost callbacks and imprecise damage metadata.
            var missed = false
            frame.pixels.withUnsafeBytes { current in
                previous.pixels.withUnsafeBytes { old in
                    for id in 0..<grid.count {
                        let (x, y, w, h) = grid.tile(id)
                        for row in y..<(y + h) {
                            let start = (row * grid.width + x) * 4
                            if memcmp(current.baseAddress! + start, old.baseAddress! + start, w * 4) != 0 {
                                if !candidates.contains(id) { missed = true }
                                changed.insert(id)
                                break
                            }
                        }
                    }
                }
            }
            if missed { metadataMisses += 1; baseline = true }
            if changed.isEmpty { return nil }
        }
        if baseline { changed = IndexSet(integersIn: 0..<grid.count) }
        var raw = Data(count: min(grid.bytes, changed.count * 64 * 64 * 4))
        var length = 0
        raw.withUnsafeMutableBytes { dst in
            frame.pixels.withUnsafeBytes { src in
                for id in changed {
                    let (x, y, w, h) = grid.tile(id)
                    for row in y..<(y + h) {
                        memcpy(dst.baseAddress! + length, src.baseAddress! + (row * grid.width + x) * 4, w * 4)
                        length += w * 4
                    }
                }
            }
        }
        raw.count = length
        var compressed = Data(count: length)
        let size = compressed.withUnsafeMutableBytes { dst in
            raw.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, length,
                                          src.bindMemory(to: UInt8.self).baseAddress!, length, nil, COMPRESSION_LZFSE)
            }
        }
        if baseline { generation += 1; sequence = 0 } else { sequence += 1 }
        var packet = Data()
        for value: UInt32 in [0x4d520001, generation, sequence, UInt32(grid.width), UInt32(grid.height),
                              UInt32(changed.count), UInt32(length), size == 0 ? 0 : 1] {
            packet.put(value)
        }
        for id in changed { packet.put(UInt32(id)) }
        if size == 0 { packet.append(raw) } else { packet.append(compressed.prefix(size)) }
        previous = frame
        return Update(packet: packet, generation: generation, sequence: sequence, tiles: changed.count)
    }
}

package struct TileDecoder {
    package init() {}
    package private(set) var image: Frame?
    package private(set) var generation: UInt32 = 0, sequence: UInt32 = 0
    package private(set) var changed = [Int]()

    @discardableResult
    package mutating func apply(_ data: Data) throws -> Frame {
        guard data.count <= Update.limit, try data.word(0) == 0x4d520001 else { throw DesktopError.invalid }
        let gen = try data.word(4), seq = try data.word(8)
        let grid = try Grid(Int(data.word(12)), Int(data.word(16)))
        let count = Int(try data.word(20)), length = Int(try data.word(24)), codec = try data.word(28)
        let offset = 32 + count * 4
        guard gen > 0, (1...grid.count).contains(count), length <= grid.bytes, offset < data.count,
              data.count - offset <= length, codec <= 1 else { throw DesktopError.invalid }
        if seq == 0 {
            guard count == grid.count, gen > generation else { throw DesktopError.invalid }
        } else if image?.grid != grid || gen != generation || sequence == .max || seq != sequence + 1 {
            image = nil
            throw DesktopError.needBaseline
        }
        var ids = [Int](), expected = 0
        for i in 0..<count {
            let id = Int(try data.word(32 + 4 * i))
            guard id > (ids.last ?? -1), id < grid.count else { throw DesktopError.invalid }
            let tile = grid.tile(id)
            expected += tile.w * tile.h * 4
            ids.append(id)
        }
        guard expected == length else { throw DesktopError.invalid }
        var raw: Data
        if codec == 1 {
            // One extra byte detects overlong decompressed data.
            raw = Data(count: length + 1)
            let actual = raw.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, length + 1,
                                              src.bindMemory(to: UInt8.self).baseAddress! + offset,
                                              data.count - offset, nil, COMPRESSION_LZFSE)
                }
            }
            guard actual == length else { throw DesktopError.invalid }
        } else {
            guard data.count - offset == length else { throw DesktopError.invalid }
            raw = Data(data.suffix(length))
        }
        var pixels = seq == 0 ? Data(count: grid.bytes) : image!.pixels
        pixels.withUnsafeMutableBytes { dst in
            raw.withUnsafeBytes { src in
                var position = 0
                for id in ids {
                    let (x, y, w, h) = grid.tile(id)
                    for row in y..<(y + h) {
                        memcpy(dst.baseAddress! + (row * grid.width + x) * 4, src.baseAddress! + position, w * 4)
                        position += w * 4
                    }
                }
            }
        }
        let result = try Frame(grid, pixels)
        image = result
        changed = ids
        generation = gen
        sequence = seq
        return result
    }
}
