import DesktopCore
import CoreGraphics
@testable import MacRemote
import XCTest

private final class TestChannel: Channel {
    weak var other: TestChannel?
    let peer = "test"
    var traffic = 0
    var receive: ((Message, Data) throws -> Void)?
    var failure: ((String) -> Void)?
    var ready: (() -> Void)?
    var pathChanged: (() -> Void)?
    var acceptsImages = false
    var sent = [(Message, Data)]()
    var closed = false
    var notified = false
    var onSend: ((Message) -> Void)?
    var onStart: (() -> Void)?

    func start() {
        if let onStart { onStart() } else { ready?() }
    }
    func next() {}
    func send(_ kind: Message, _ data: Data) {
        XCTAssertFalse(closed)
        XCTAssertTrue(kind.permits(data.count))
        sent.append((kind, data))
        onSend?(kind)
        if let other {
            DispatchQueue.main.async {
                guard !other.closed else { return }
                if kind == .image { XCTAssertTrue(other.acceptsImages) }
                do { try other.receive?(kind, data) }
                catch { XCTFail("Unexpected protocol failure: \(error)") }
            }
        }
    }
    func close(notify: Bool) { closed = true; notified = notify; receive = nil }
}

private final class FixtureCapture: DisplayCapture {
    var authorized = true
    var failed: ((String) -> Void)?
    var started = false
    var stopped = false
    let samples = SampleBuffer()

    func start(_ display: Display, grid: Grid) async throws {
        started = true
        let frame = try Frame(grid, Data(repeating: 7, count: grid.bytes))
        samples.offer(Sample(frame: frame, dirty: nil, time: 100))
    }
    func take() -> Sample? { samples.take() }
    func stop() { stopped = true }
}

final class SessionTests: XCTestCase {
    @MainActor func testListenStatusAndRecovery() {
        let host = Session()
        host.mode = .host
        host.phase = .listening
        host.listenerChanged(.waiting(.posix(.ENETDOWN)))
        XCTAssertFalse(host.listenerReady)
        XCTAssertTrue(host.status.contains("Waiting to listen"))
        host.listenerChanged(.ready)
        XCTAssertTrue(host.listenerReady)
        XCTAssertTrue(host.status.contains("Listening on TCP 49431"))
        host.phase = .pending
        host.status = "Verify code"
        host.listenerChanged(.waiting(.posix(.ENETDOWN)))
        host.listenerChanged(.ready)
        XCTAssertEqual(host.status, "Verify code")
        host.listenerChanged(.failed(.posix(.EADDRINUSE)))
        XCTAssertEqual(host.phase, .idle)
        XCTAssertFalse(host.listenerReady)
        XCTAssertTrue(host.status.contains("49431 is already in use"))
    }

    @MainActor func testHostApprovalAndStop() throws {
        let host = Session()
        host.mode = .host
        host.phase = .listening
        let display = TestChannel()
        host.register(display)
        try display.receive?(.request, Data())
        XCTAssertEqual(host.phase, .pending)
        XCTAssertEqual(display.sent.map(\.0), [.challenge])
        XCTAssertFalse(host.grant)
        let stray = TestChannel()
        host.register(stray)
        XCTAssertTrue(stray.closed)
        host.approve()
        XCTAssertEqual(host.phase, .binding)
        XCTAssertEqual(display.sent.map(\.0), [.challenge, .approved])
        let control = TestChannel()
        host.register(control)
        try control.receive?(.bind, display.sent[1].1)
        XCTAssertEqual(host.phase, .active)
        XCTAssertEqual(control.sent.first?.0, .ready)
        XCTAssertEqual(control.sent.first?.1, Data([0]))
        XCTAssertThrowsError(try control.receive?(.input, JSONEncoder().encode(Input(.down))))
        host.stop()
        XCTAssertTrue(control.closed && display.closed)
        XCTAssertNil(host.image)
        XCTAssertEqual(host.phase, .idle)
    }

    @MainActor func testRefusedViewerRetriesOnlySelectedAddressAndStops() throws {
        let address = try Address.resolve("192.168.5.11")
        let pin = String(repeating: "c", count: 64)
        var time = 100.0
        var requests = [TestChannel]()
        var request = expectation(description: "first connection")
        let viewer = Session(uptime: { time }, openChannel: { endpoint, fingerprint in
            XCTAssertEqual(endpoint, address)
            XCTAssertEqual(fingerprint, pin)
            let link = TestChannel()
            requests.append(link)
            link.onStart = { request.fulfill() }
            return link
        })
        defer { viewer.stop() }
        viewer.mode = .viewer
        viewer.host = "192.168.5.11"
        viewer.pin = pin
        viewer.start()
        wait(for: [request], timeout: 2)
        for delay in [1, 2, 4, 8, 16] {
            let link = try XCTUnwrap(requests.last)
            link.failure?("Connection refused")
            XCTAssertTrue(link.closed)
            XCTAssertEqual(viewer.phase, .retrying)
            XCTAssertTrue(viewer.status.contains("Retrying in \(delay)s"))
            XCTAssertNil(viewer.image)
            XCTAssertFalse(viewer.canSend)
            request = expectation(description: "retry after \(delay)s")
            time += Double(delay)
            wait(for: [request], timeout: 2)
        }
        requests.last?.failure?("Connection refused")
        XCTAssertEqual(requests.count, 6)
        XCTAssertTrue(requests.allSatisfy(\.closed))
        XCTAssertTrue(requests.allSatisfy { $0.sent.isEmpty })
        XCTAssertEqual(viewer.phase, .idle)
        XCTAssertTrue(viewer.status.contains("Connection refused"))
    }

    @MainActor func testViewerOrderingAndDisconnect() throws {
        let display = TestChannel(), control = TestChannel()
        let request = expectation(description: "display request")
        let ack = expectation(description: "baseline ack")
        display.onSend = { if $0 == .request { request.fulfill() } }
        control.onSend = { if $0 == .ack { ack.fulfill() } }
        var links = [display, control]
        let viewer = Session(openChannel: { _, _ in try XCTUnwrap(links.isEmpty ? nil : links.removeFirst()) })
        viewer.mode = .viewer
        viewer.host = "127.0.0.1"
        viewer.pin = String(repeating: "a", count: 64)
        viewer.start()
        defer { viewer.stop() }
        wait(for: [request], timeout: 3)
        var challenge = Data()
        challenge.put(234567)
        try display.receive?(.challenge, challenge)
        XCTAssertEqual(viewer.code, "234567")
        try display.receive?(.approved, Data(repeating: 1, count: 32))
        XCTAssertEqual(control.sent.first?.0, .bind)
        try control.receive?(.ready, Data([1]))
        XCTAssertFalse(viewer.canSend)
        viewer.send(Input(.keyDown))
        XCTAssertFalse(control.sent.contains { $0.0 == .input })
        var encoder = TileEncoder()
        let frame = try Frame(Grid(72, 64), Data(repeating: 77, count: 72 * 64 * 4))
        try display.receive?(.image, XCTUnwrap(encoder.encode(frame, dirty: nil)).packet)
        wait(for: [ack], timeout: 2)
        XCTAssertEqual(viewer.image?.pixels, frame.pixels)
        XCTAssertTrue(viewer.canSend)
        viewer.beginMeasurement()
        viewer.send(Input(.move, x: 0.1))
        viewer.send(Input(.move, x: 0.2))
        viewer.send(Input(.down))
        viewer.send(Input(.up))
        let events = try control.sent.filter { $0.0 == .input }.map { try JSONDecoder().decode(Input.self, from: $0.1) }
        XCTAssertEqual(events.map(\.kind), [.move, .down, .up])
        XCTAssertEqual(events.first?.x, 0.2)
        let replacement = expectation(description: "same size baseline")
        control.onSend = { if $0 == .ack { replacement.fulfill() } }
        viewer.send(Input(.move, x: 0.4))
        try display.receive?(.image, XCTUnwrap(encoder.encode(frame, dirty: nil)).packet)
        wait(for: [replacement], timeout: 2)
        let ordered = control.sent.filter { $0.0 == .input || $0.0 == .ack }
        XCTAssertEqual(ordered.suffix(2).map(\.0), [.input, .ack])
        let move = try JSONDecoder().decode(Input.self, from: XCTUnwrap(ordered.dropLast().last?.1))
        XCTAssertEqual(move.x, 0.4)
        XCTAssertEqual(move.generation, 1)
        XCTAssertEqual(try ordered.last?.1.word(0), 2)
        display.pathChanged?()
        XCTAssertFalse(viewer.canSend)
        let draining = expectation(description: "drain pre-handoff delta")
        control.onSend = { if $0 == .ack { draining.fulfill() } }
        let after = try Frame(frame.grid, Data(repeating: 33, count: frame.grid.bytes))
        let full = CGRect(x: 0, y: 0, width: 72, height: 64)
        try display.receive?(.image, XCTUnwrap(encoder.encode(after, dirty: [full])).packet)
        wait(for: [draining], timeout: 2)
        XCTAssertFalse(viewer.canSend)
        XCTAssertEqual(viewer.image?.pixels, frame.pixels)
        let fresh = expectation(description: "fresh baseline after handoff")
        control.onSend = { if $0 == .ack { fresh.fulfill() } }
        try display.receive?(.image, XCTUnwrap(encoder.encode(after, dirty: nil)).packet)
        wait(for: [fresh], timeout: 2)
        XCTAssertTrue(viewer.canSend)
        XCTAssertEqual(viewer.image?.pixels, after.pixels)
        viewer.send(Input(.move, x: 0.3))
        control.failure?("route lost")
        XCTAssertNil(viewer.measurement)
        XCTAssertEqual(viewer.measurements.count, 1)
        XCTAssertTrue(viewer.measurements[0].hasSuffix(",interrupted"))
        XCTAssertEqual(viewer.phase, .retrying)
        XCTAssertNil(viewer.image)
        XCTAssertTrue(control.closed && display.closed)
        XCTAssertFalse(viewer.canSend)
        XCTAssertFalse(viewer.control)
        viewer.stop()
        XCTAssertEqual(viewer.phase, .idle)
        XCTAssertEqual(control.sent.filter { $0.0 == .input }.count, 4)
    }

    @MainActor func testSettledDisplayRecoversWithoutAnotherDirtyFrame() throws {
        var time = 100.0
        var streams = [FixtureCapture]()
        let host = Session(makeCapture: {
            let stream = FixtureCapture()
            streams.append(stream)
            return stream
        }, uptime: { time })
        defer { host.stop() }
        host.mode = .host
        host.phase = .listening
        host.selected = 42
        host.displays = [Display(id: 42, name: "Fixture", bounds: CGRect(x: 0, y: 0, width: 128, height: 64),
                                width: 128, height: 64)]
        let display = TestChannel(), control = TestChannel()
        host.register(display)
        try display.receive?(.request, Data())
        host.approve()
        host.register(control)
        let secret = try XCTUnwrap(display.sent.last?.1)
        try control.receive?(.bind, secret)
        var decoder = TileDecoder()
        let grid = try Grid(128, 64)
        for i in 0...10 {
            let ready = expectation(description: "display batch \(i)")
            display.onSend = { if $0 == .image { ready.fulfill() } }
            if i == 0 {
                try control.receive?(.refresh, Data())
            } else if i < 9 {
                let frame = try Frame(grid, Data(repeating: UInt8(i + 7), count: grid.bytes))
                streams.last?.samples.offer(Sample(frame: frame, dirty: [CGRect(x: 0, y: 0, width: 128, height: 64)], time: time))
            } else if i == 10 {
                // No new damage. A fresh capture at the original scale must be requested.
                time += 2.1
            }
            wait(for: [ready], timeout: 2)
            display.onSend = nil
            let packet = try XCTUnwrap(display.sent.last?.1)
            let frame = try decoder.apply(packet)
            if i == 9 {
                XCTAssertEqual(frame.grid, try Grid(96, 48))
            } else {
                XCTAssertEqual(frame.grid, grid)
            }
            if i >= 9 { XCTAssertEqual(decoder.sequence, 0) }
            if i < 9 { time += 0.2 }
            try control.receive?(.ack, packet.subdata(in: 4..<12))
        }
        XCTAssertEqual(streams.count, 3)
        XCTAssertTrue(streams.dropLast().allSatisfy(\.stopped))
        XCTAssertEqual(decoder.image?.pixels, Data(repeating: 7, count: grid.bytes))
    }

    @MainActor func testReconnectNeedsFreshApprovalAndCannotReplayControl() throws {
        var time = 100.0
        let pin = String(repeating: "a", count: 64)
        let address = try Address.resolve("100.74.8.9")
        let host = Session(events: RemoteInput(authorized: { true }, deliver: { _ in
            XCTFail("Unexpected posted input")
        }), makeCapture: { FixtureCapture() }, uptime: { time })
        host.mode = .host
        host.phase = .listening
        host.selected = 42
        host.displays = [Display(id: 42, name: "Fixture", bounds: CGRect(x: 0, y: 0, width: 64, height: 64),
                                width: 64, height: 64)]
        var pending = expectation(description: "first approval")
        var ack = expectation(description: "first baseline")
        var links = [TestChannel]()
        let viewer = Session(uptime: { time }, openChannel: { endpoint, fingerprint in
            XCTAssertEqual(endpoint, address)
            XCTAssertEqual(fingerprint, pin)
            let server = TestChannel(), client = TestChannel()
            server.other = client
            client.other = server
            links.append(client)
            server.onSend = { if $0 == .challenge { pending.fulfill() } }
            client.onSend = { if $0 == .ack { ack.fulfill() } }
            host.register(server)
            return client
        })
        defer { viewer.stop(); host.stop() }
        viewer.mode = .viewer
        viewer.host = " 100.74.8.9\n"
        viewer.pin = pin
        viewer.start()
        wait(for: [pending], timeout: 2)
        host.grant = true
        host.approve()
        wait(for: [ack], timeout: 2)
        XCTAssertTrue(viewer.canSend)
        let oldControl = try XCTUnwrap(links.last)
        let oldToken = try XCTUnwrap(oldControl.sent.first { $0.0 == .bind }?.1)
        viewer.send(Input(.move, x: 0.7))
        oldControl.other?.failure?("outage")
        oldControl.failure?("outage")
        XCTAssertTrue(links.allSatisfy(\.closed))
        XCTAssertEqual(viewer.phase, .retrying)
        XCTAssertFalse(viewer.canSend)
        XCTAssertNil(viewer.image)
        // Restore the fixture server without opening an actual listener.
        host.phase = .listening
        host.displays[0] = Display(id: 42, name: "Resized", bounds: CGRect(x: 0, y: 0, width: 80, height: 64),
                                   width: 80, height: 64)
        pending = expectation(description: "new approval")
        ack = expectation(description: "fresh baseline")
        time += 1.1
        wait(for: [pending], timeout: 2)
        XCTAssertEqual(host.phase, .pending)
        XCTAssertFalse(host.grant)
        XCTAssertFalse(host.control)
        XCTAssertNil(viewer.image)
        viewer.send(Input(.keyDown, code: 12))
        host.approve()
        wait(for: [ack], timeout: 2)
        XCTAssertEqual(links.count, 4)
        let newControl = try XCTUnwrap(links.last)
        XCTAssertNotEqual(try XCTUnwrap(newControl.sent.first { $0.0 == .bind }?.1), oldToken)
        XCTAssertEqual(viewer.image?.grid, try Grid(80, 64))
        XCTAssertEqual(viewer.image?.pixels, Data(repeating: 7, count: 80 * 64 * 4))
        XCTAssertFalse(viewer.canSend)
        viewer.send(Input(.down))
        XCTAssertFalse(links.flatMap(\.sent).contains { $0.0 == .input })
    }

    @MainActor func testDragSurvivesMetadataLossButStopsOnResizeAndHandoff() throws {
        let capture = FixtureCapture()
        var recorded = [CGEventType]()
        let events = RemoteInput(authorized: { true }, deliver: { recorded.append($0.type) })
        let host = Session(events: events, makeCapture: { capture }, uptime: { 100 })
        defer { host.stop() }
        host.mode = .host
        host.phase = .listening
        host.selected = 42
        host.displays = [Display(id: 42, name: "Fixture", bounds: CGRect(x: 0, y: 0, width: 64, height: 64),
                                width: 64, height: 64)]
        let display = TestChannel(), control = TestChannel()
        host.register(display)
        try display.receive?(.request, Data())
        host.grant = true
        host.approve()
        host.register(control)
        try control.receive?(.bind, XCTUnwrap(display.sent.last?.1))

        func baseline(width: Int, first: Bool = false) throws -> Data {
            let sent = expectation(description: "full image")
            display.onSend = { if $0 == .image { sent.fulfill() } }
            defer { display.onSend = nil }
            if first {
                try control.receive?(.refresh, Data())
            } else {
                let grid = try Grid(width, 64)
                let frame = try Frame(grid, Data(repeating: 42, count: grid.bytes))
                capture.samples.offer(Sample(frame: frame, dirty: nil, time: 100))
            }
            wait(for: [sent], timeout: 2)
            let packet = try XCTUnwrap(display.sent.last?.1)
            XCTAssertEqual(try packet.word(8), 0)
            return packet.subdata(in: 4..<12)
        }
        func input(_ kind: Input.Kind, _ id: Data, code: Int = 0) throws {
            let event = Input(kind, x: 0.5, y: 0.5, code: code, generation: try id.word(0))
            try control.receive?(.input, JSONEncoder().encode(event))
        }

        let initial = try baseline(width: 64, first: true)
        try control.receive?(.ack, initial)
        try input(.keyDown, initial, code: 12)
        try input(.down, initial)
        let full = try baseline(width: 64)
        try input(.move, initial)
        XCTAssertEqual(recorded, [.keyDown, .leftMouseDown, .leftMouseDragged])
        try control.receive?(.ack, full)
        try input(.up, initial)
        XCTAssertEqual(recorded.count, 3, "Ignore events from the replaced generation")
        try input(.move, full)
        XCTAssertEqual(recorded.last, .leftMouseDragged)
        let resized = try baseline(width: 80)
        XCTAssertEqual(recorded.suffix(2), [.keyUp, .leftMouseUp])
        XCTAssertFalse(events.hasHeldInput)
        try input(.down, full)
        try input(.down, resized)
        XCTAssertFalse(events.hasHeldInput)
        try control.receive?(.ack, resized)
        try input(.down, resized)
        XCTAssertTrue(events.hasHeldInput)
        control.pathChanged?()
        XCTAssertFalse(events.hasHeldInput)
        XCTAssertEqual(recorded.last, .leftMouseUp)
        try input(.down, resized)
        XCTAssertFalse(events.hasHeldInput)
    }

    @MainActor func testPairedSessionsTimeoutWhileHoldingInput() throws {
        try checkInputInterruption(revoke: false)
    }

    @MainActor func testInputPermissionRevokedBeforeNextTick() throws {
        try checkInputInterruption(revoke: true)
    }

    @MainActor private func checkInputInterruption(revoke: Bool) throws {
        let capture = FixtureCapture()
        var time = 100.0
        var authorized = true
        var recorded = [CGEvent]()
        let pressed = expectation(description: "key and button held")
        let posted = expectation(description: "host acknowledged key after posting")
        let events = RemoteInput(authorized: { authorized }, deliver: { event in
            recorded.append(event)
            if event.type == .leftMouseDown { pressed.fulfill() }
        })
        let host = Session(events: events, makeCapture: { capture }, uptime: { time })
        host.mode = .host
        host.phase = .listening
        host.selected = 42
        host.displays = [Display(id: 42, name: "Fixture", bounds: CGRect(x: -64, y: 20, width: 64, height: 32),
                                width: 128, height: 64)]
        let pending = expectation(description: "pending host approval")
        let image = expectation(description: "first viewer acknowledgment")
        var clients = [TestChannel]()
        let viewer = Session(openChannel: { _, _ in
            let server = TestChannel(), client = TestChannel()
            client.other = server
            server.other = client
            clients.append(client)
            server.onSend = { kind in
                if kind == .challenge { pending.fulfill() }
                if kind == .posted {
                    XCTAssertEqual(recorded.last?.type, .keyDown)
                    posted.fulfill()
                }
            }
            client.onSend = { if $0 == .ack { image.fulfill() } }
            host.register(server)
            return client
        })
        defer { viewer.stop(); host.stop() }
        viewer.mode = .viewer
        viewer.host = "127.0.0.1"
        viewer.pin = String(repeating: "b", count: 64)
        viewer.start()
        wait(for: [pending], timeout: 2)
        XCTAssertFalse(capture.started)
        XCTAssertNil(viewer.image)
        host.grant = true
        host.approve()
        XCTAssertFalse(capture.started)
        wait(for: [image], timeout: 3)
        XCTAssertTrue(capture.started)
        XCTAssertTrue(viewer.canSend)
        XCTAssertEqual(viewer.image?.pixels, Data(repeating: 7, count: 128 * 64 * 4))
        viewer.beginMeasurement()
        viewer.send(Input(.keyDown, code: 12))
        viewer.send(Input(.down, x: 0.5, y: 0.25))
        wait(for: [pressed, posted], timeout: 2)
        XCTAssertTrue(events.hasHeldInput)
        XCTAssertEqual(recorded.map(\.type), [.keyDown, .leftMouseDown])
        XCTAssertEqual(recorded.last?.location, CGPoint(x: -32, y: 28))
        if revoke { authorized = false } else { time += 7 }
        // Deliver a key before the timer checks permissions and heartbeat liveness.
        let late = Input(.keyDown, code: 14, generation: 1)
        let server = try XCTUnwrap(clients.last?.other)
        try server.receive?(.input, JSONEncoder().encode(late))
        if revoke {
            XCTAssertTrue(server.notified, "End the peer session instead of initiating reconnect")
            XCTAssertEqual(host.phase, .idle)
            XCTAssertTrue(host.status.contains("permission"))
        }
        XCTAssertTrue(capture.stopped)
        XCTAssertFalse(events.hasHeldInput)
        XCTAssertEqual(recorded.map(\.type), [.keyDown, .leftMouseDown, .keyUp, .leftMouseUp])
        XCTAssertFalse(host.control)
        XCTAssertTrue(server.closed)
    }
}
