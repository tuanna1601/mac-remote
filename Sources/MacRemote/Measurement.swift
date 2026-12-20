import Foundation
import DesktopCore

// One viewer workload, scoped to one connection. No image or input content is retained.
final class Measurement {
    private struct Latencies {
        private var histogram = [Int: Int]()
        private(set) var count = 0

        mutating func add(_ seconds: Double) {
            let ms = Int((seconds * 1000).rounded())
            histogram[ms, default: 0] += 1
            count += 1
        }

        var p95: String {
            var rank = (count * 95 + 99) / 100
            for ms in histogram.keys.sorted() {
                rank -= histogram[ms]!
                if rank <= 0 { return String(ms) }
            }
            return ""
        }
    }

    static let header = [
        "start_utc", "workload", "start_width", "start_height", "end_width", "end_height",
        "duration_s", "app_bytes", "app_mb_per_min", "mean_rtt_ms", "decoded_batches",
        "presented_frames", "delivered_fps", "key_downs", "post_acks", "post_ack_p95_ms",
        "acks_during_image", "post_ack_during_image_p95_ms", "result"
    ].joined(separator: ",")

    let workload: String
    let start: Double
    private let date = ISO8601DateFormatter().string(from: Date())
    private let initialBytes: Int
    private let initialGrid: Grid
    private var grid: Grid
    private var lastRevision: Int
    private var rttCount = 0, rttTotal = 0.0
    private var pending = [UInt32: Double]()
    private var latencies = Latencies(), duringImage = Latencies()
    private var keys = 0, decoded = 0, presented = 0

    init(workload: String, start: Double, bytes: Int, grid: Grid, revision: Int) {
        self.workload = workload
        self.start = start
        initialBytes = bytes
        initialGrid = grid
        self.grid = grid
        lastRevision = revision
    }

    func decoded(_ grid: Grid) {
        decoded += 1
        self.grid = grid
    }

    func displayed(revision: Int) {
        guard revision > lastRevision else { return }
        lastRevision = revision
        presented += 1
    }

    func heartbeat(_ seconds: Double) {
        rttCount += 1
        rttTotal += seconds
    }

    func keyDown(id: UInt32, now: Double) -> UInt32? {
        keys += 1
        if pending.count >= 512 { pending = pending.filter { now - $0.value <= 6 } }
        guard pending.count < 512 else { return nil }
        pending[id] = now
        return id
    }

    func posted(id: UInt32, now: Double, outstandingBytes: UInt32) {
        guard let sent = pending.removeValue(forKey: id), now >= sent else { return }
        let elapsed = now - sent
        latencies.add(elapsed)
        if outstandingBytes > 0 { duringImage.add(elapsed) }
    }

    func row(end: Double, bytes: Int, interrupted: Bool) -> String {
        func decimal(_ value: Double) -> String {
            String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        let elapsed = max(end - start, 0)
        let traffic = max(bytes - initialBytes, 0)
        let rate = elapsed > 0 ? decimal(Double(traffic) * 60 / elapsed / 1e6) : ""
        let fps = elapsed > 0 ? decimal(Double(presented) / elapsed) : ""
        let rtt = rttCount > 0 ? decimal(1000 * rttTotal / Double(rttCount)) : ""
        return [
            date, workload, String(initialGrid.width), String(initialGrid.height), String(grid.width),
            String(grid.height), decimal(elapsed), String(traffic), rate, rtt, String(decoded),
            String(presented), fps, String(keys), String(latencies.count), latencies.p95,
            String(duringImage.count), duringImage.p95, interrupted ? "interrupted" : "finished"
        ].joined(separator: ",")
    }
}
