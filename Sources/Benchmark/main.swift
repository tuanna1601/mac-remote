import CoreGraphics
import CoreText
import DesktopCore
import Foundation

// Deterministic fixtures. Both codecs consume the same BGRA bytes in the same order.
struct Fixture {
    let grid: Grid
    let editor: Data
    let rowBytes: Int

    init(_ grid: Grid) throws {
        self.grid = grid
        rowBytes = grid.width * 4
        let rows = grid.height + 2048
        guard let context = CGContext(data: nil, width: grid.width, height: rows,
            bitsPerComponent: 8, bytesPerRow: grid.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { throw DesktopError.failed("Cannot allocate fixture") }
        context.setFillColor(red: 0.08, green: 0.11, blue: 0.16, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: grid.width, height: rows))
        let font = CTFontCreateWithName("Menlo" as CFString, 18, nil)
        for i in 0..<(rows / 26) {
            let text = NSAttributedString(string: "  \(i)    let item\(i) = display.update(frame: frames[\(i % 90)])", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.92, alpha: 1)
            ])
            context.textPosition = CGPoint(x: 24, y: rows - 26 * (i + 1))
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        editor = Data(bytes: context.data!, count: grid.width * 4 * rows)
    }

    func sample(_ workload: String, _ index: Int) throws -> (Frame, [CGRect]) {
        let start = workload == "scrolling" ? (index * 13 % 2048) * rowBytes : 0
        var data = editor.subdata(in: start..<(start + grid.bytes))
        var dirty = [CGRect(x: 0, y: 0, width: grid.width, height: grid.height)]
        switch workload {
        case "idle": dirty = []
        case "typing":
            // Add glyph-sized marks and move the caret, including across tile boundaries.
            let startX = min(800, grid.width - 320)
            let x = startX + index * 10
            for col in stride(from: startX, to: x, by: 10) {
                for row in 114..<128 where (row + col) % 5 != 0 {
                    let offset = row * rowBytes + col * 4
                    data.resetBytes(in: offset..<(offset + 24))
                }
            }
            for row in 110..<130 {
                let offset = row * rowBytes + x * 4
                data.replaceSubrange(offset..<(offset + 8), with: repeatElement(UInt8.max, count: 8))
            }
            dirty = [CGRect(x: x - 10, y: 110, width: 14, height: 20)]
        case "video":
            data.withUnsafeMutableBytes { bytes in
                let p = bytes.bindMemory(to: UInt32.self)
                for y in 0..<grid.height {
                    for x in 0..<grid.width {
                        let u = x + index * 7, v = y + index * 3
                        let b = (u / 4 + v / 8) & 255
                        let g = ((u / 16) ^ (v / 8)) & 255
                        let r = ((u * v) >> 13) & 255
                        p[y * grid.width + x] = 0xff000000 | UInt32(r << 16 | g << 8 | b)
                    }
                }
            }
        default: break
        }
        return (try Frame(grid, data), dirty)
    }
}

private func p95Milliseconds(_ seconds: [Double]) -> String {
    let index = (seconds.count * 95 + 99) / 100 - 1
    return String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), seconds.sorted()[index] * 1000)
}

func run() throws {
    let args = CommandLine.arguments
    if args.contains("--congestion") { try congestion(); return }
    let grid = try args.contains("--retina") ? Grid(3840, 2160) : Grid(1920, 1080)
    let fixture = try Fixture(grid)
    let frames = args.contains("--quick") ? 3 : 30
    let workloads = ["idle", "typing", "scrolling", "video"]
    if let flag = args.firstIndex(of: "--raw") {
        guard flag + 1 < args.count, workloads.contains(args[flag + 1]) else { throw DesktopError.invalid }
        let name = args[flag + 1]
        let count = name == "idle" && !args.contains("--quick") ? 900 : frames
        for index in 0...count {
            try FileHandle.standardOutput.write(contentsOf: fixture.sample(name, index).0.pixels)
        }
        return
    }
    print("workload,width,height,samples,updates,baseline_bytes,delta_bytes,mismatched_pixels,metadata_misses,tile_roundtrip_ms,h264_bytes,h264_frames,h264_encode_ms,tile_roundtrip_p95_ms,h264_decode_ms,h264_roundtrip_p95_ms")
    for name in workloads {
        var encoder = TileEncoder(), decoder = TileDecoder()
        var bytes = 0, initial = 0, updates = 0, differences = 0
        var roundTrips = [Double]()
        let video = args.contains("--h264") ? try Video(grid: grid) : nil
        let count = name == "idle" && !args.contains("--quick") ? 900 : frames
        for index in 0...count {
            let (source, dirty) = try fixture.sample(name, index)
            let start = ProcessInfo.processInfo.systemUptime
            if let batch = try encoder.encode(source, dirty: dirty) {
                if index == 0 { initial = batch.packet.count }
                else { bytes += batch.packet.count; updates += 1 }
                try decoder.apply(batch.packet)
            }
            roundTrips.append(ProcessInfo.processInfo.systemUptime - start)
            differences += try source.differences(from: decoder.image!)
            try video?.submit(source, at: index)
        }
        let tileTotal = Int(roundTrips.reduce(0, +) * 1000)
        let encoded = video.map { "\($0.bytes),\($0.frames),\(Int($0.encodeSeconds * 1000))" } ?? ",,"
        let decoded = video.map { "\(Int($0.decodeSeconds * 1000)),\(p95Milliseconds($0.roundTrips))" } ?? ","
        print("\(name),\(grid.width),\(grid.height),\(count + 1),\(updates),\(initial),\(bytes),\(differences),\(encoder.metadataMisses),\(tileTotal),\(encoded),\(p95Milliseconds(roundTrips)),\(decoded)")
        guard differences == 0, name != "idle" || updates == 0 else { throw DesktopError.invalid }
    }
}

do { try run() } catch {
    fputs("Benchmark failed: \(error.localizedDescription)\n", stderr)
    exit(1)
}
