import CoreGraphics
import DesktopCore
import Foundation

// Virtual time. One lost 1,400-byte segment per 100 segments costs one RTT per
// affected batch plus retransmission bytes. This is a queue test, not a TCP model.
func congestion() throws {
    let rtt = 0.1
    let ticks = 450
    print("workload,mbps,source_frames,batches,coalesced,bytes,lost_segments,peak_batch_bytes,final_fps_limit,final_scale,mismatched_pixels")
    for workload in ["typing", "scrolling"] {
        var encoder = TileEncoder(), decoder = TileDecoder(), pacing = Pacing()
        var fixture = try Fixture(Grid(1920, 1080))
        let samples = SampleBuffer()
        var segments = 0
        var readyAt = 0.0
        for (stage, rate) in [10, 2, 10].enumerated() {
            var batches = 0, merged = 0, bytes = 0, lost = 0, peak = 0, diff = 0
            var latest: Frame?
            var waiting = false
            for tick in 0...ticks {
                let time = Double(stage * ticks + tick) / 30
                // Drain the pending sample even if the last capture was made mid-transfer.
                if tick < ticks {
                    let width = Int(pacing.scale * 1920)
                    if fixture.grid.width != width {
                        fixture = try Fixture(Grid(width, Int(pacing.scale * 1080)))
                    }
                    let index = workload == "typing" ? tick % 31 : stage * ticks + tick
                    let (frame, rects) = try fixture.sample(workload, index)
                    let dirty = index == 0 ? [CGRect(x: 0, y: 0, width: width, height: frame.grid.height)] : rects
                    // Deliberately omit a damage record to mimic a missed callback.
                    samples.offer(Sample(frame: frame, dirty: tick == 223 ? [] : dirty, time: time))
                    latest = frame
                    if waiting { merged += 1 }
                    waiting = true
                    if time < readyAt { continue }
                }
                guard let sample = samples.take() else { continue }
                waiting = false
                guard let batch = try encoder.encode(sample.frame, dirty: sample.dirty) else { continue }
                let size = batch.packet.count + 5
                let packets = (size + 1399) / 1400
                let dropped = (segments + packets) / 100 - segments / 100
                segments += packets
                lost += dropped
                let transfer = Double(size + dropped * 1400) * 8 / (Double(rate) * 1e6)
                let delay = transfer + (dropped == 0 ? rtt : 2 * rtt)
                readyAt = max(time, readyAt) + max(pacing.interval(bytes: size), delay)
                pacing.observe(bytes: size, delay: delay, rtt: rtt)
                let output = try decoder.apply(batch.packet)
                diff += try output.differences(from: sample.frame)
                batches += 1
                bytes += size
                peak = max(peak, size)
            }
            guard let latest, let image = decoder.image, image.pixels == latest.pixels, diff == 0
            else { throw DesktopError.failed("Stale image after congestion.") }
            print("\(workload),\(rate),\(ticks),\(batches),\(merged),\(bytes),\(lost),\(peak),\(pacing.fps),\(pacing.scale),\(diff)")
        }
    }
}
