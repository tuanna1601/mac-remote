import DesktopCore
@testable import MacRemote
import XCTest

final class MeasurementTests: XCTestCase {
    private func fields(_ row: String) throws -> [String: String] {
        let columns = Measurement.header.components(separatedBy: ",")
        let values = row.components(separatedBy: ",")
        XCTAssertEqual(columns.count, values.count)
        return Dictionary(uniqueKeysWithValues: zip(columns, values))
    }

    func testUniquePresentationsAndBytesSinceStart() throws {
        let grid = try Grid(1920, 1080)
        let run = Measurement(workload: "Scrolling", start: 100, bytes: 500, grid: grid, revision: 8)
        run.heartbeat(0.010)
        run.heartbeat(0.040)
        run.decoded(grid)
        run.decoded(grid)
        run.decoded(try Grid(960, 540))
        for revision in [8, 9, 9, 11, 11] { run.displayed(revision: revision) }
        let metrics = try fields(run.row(end: 102, bytes: 1_000_500, interrupted: false))
        XCTAssertEqual(metrics["app_bytes"], "1000000")
        XCTAssertEqual(metrics["app_mb_per_min"], "30.000")
        XCTAssertEqual(metrics["decoded_batches"], "3")
        XCTAssertEqual(metrics["presented_frames"], "2")
        XCTAssertEqual(metrics["delivered_fps"], "1.000")
        XCTAssertEqual(metrics["mean_rtt_ms"], "25.000")
        XCTAssertEqual(metrics["end_width"], "960")
        XCTAssertEqual(metrics["post_ack_p95_ms"], "")
        XCTAssertEqual(metrics["result"], "finished")
    }

    func testInputReceiptsOnlyCountOnceAndSeparateInFlightBatches() throws {
        let run = Measurement(workload: "Typing", start: 0, bytes: 0, grid: try Grid(512, 256), revision: 1)
        for id: UInt32 in 1...20 {
            XCTAssertEqual(run.keyDown(id: id, now: 0), id)
            run.posted(id: id, now: Double(id) / 100, outstandingBytes: id == 20 ? 16000 : 0)
            run.posted(id: id, now: 4, outstandingBytes: 500)
        }
        _ = run.keyDown(id: 21, now: 1)
        run.posted(id: 777, now: 2, outstandingBytes: 0)
        let metrics = try fields(run.row(end: 4, bytes: 100, interrupted: true))
        XCTAssertEqual(metrics["key_downs"], "21")
        XCTAssertEqual(metrics["post_acks"], "20")
        XCTAssertEqual(metrics["post_ack_p95_ms"], "190")
        XCTAssertEqual(metrics["acks_during_image"], "1")
        XCTAssertEqual(metrics["post_ack_during_image_p95_ms"], "200")
        XCTAssertEqual(metrics["mean_rtt_ms"], "")
        XCTAssertEqual(metrics["result"], "interrupted")
        XCTAssertTrue(Message.posted.permits(8))
        XCTAssertFalse(Message.posted.permits(9))
    }
}
