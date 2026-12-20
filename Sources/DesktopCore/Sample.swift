import CoreGraphics
import Foundation

package struct Sample {
    package let frame: Frame
    package var dirty: [CGRect]?
    package let time: Double

    package init(frame: Frame, dirty: [CGRect]?, time: Double) {
        self.frame = frame
        self.dirty = dirty
        self.time = time
    }
}

// Keep only the newest complete snapshot and damage since the last take.
// A discontinuity or excessive damage forces the next batch to be a baseline.
package final class SampleBuffer {
    private let lock = NSLock()
    private var latest: Sample?

    package init() {}

    package func offer(_ sample: Sample) {
        lock.lock()
        defer { lock.unlock() }
        var next = sample
        if let previous = latest {
            if previous.frame.grid == sample.frame.grid, let old = previous.dirty,
               let new = sample.dirty, old.count + new.count <= 4096 {
                next.dirty = old + new
            } else { next.dirty = nil }
        }
        latest = next
    }

    package func take() -> Sample? {
        lock.lock()
        defer { latest = nil; lock.unlock() }
        return latest
    }
}
