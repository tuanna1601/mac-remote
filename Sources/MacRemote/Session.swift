import AppKit
import Combine
import DesktopCore
import Network

protocol Channel: AnyObject {
    var peer: String { get }
    var traffic: Int { get }
    var receive: ((Message, Data) throws -> Void)? { get set }
    var failure: ((String) -> Void)? { get set }
    var ready: (() -> Void)? { get set }
    var pathChanged: (() -> Void)? { get set }
    var acceptsImages: Bool { get set }
    func start()
    func next()
    func send(_ kind: Message, _ data: Data)
    func close(notify: Bool)
}

extension Channel {
    func send(_ kind: Message) { send(kind, Data()) }
    func close() { close(notify: false) }
}
extension Link: Channel {}

enum Mode: String, CaseIterable { case demo = "Local demo", host = "Share", viewer = "Connect" }
enum Phase { case idle, listening, connecting, pending, binding, active, retrying }

final class Codec {
    let worker = DispatchQueue(label: "tiles", qos: .userInitiated)
    var encoder = TileEncoder()
    var decoder = TileDecoder()
}

final class Session: ObservableObject {
    @Published var mode = Mode.demo
    @Published var displays = Display.all()
    @Published var selected = CGMainDisplayID()
    @Published var native = false
    @Published var host = ""
    @Published var pin = ""
    @Published var budget = 0.0
    @Published var grant = false
    @Published var phase = Phase.idle
    @Published var status = "Ready"
    @Published var stats = ""
    @Published var image: Frame?
    private(set) var revision = 0
    private(set) var changed = [Int]()
    @Published var control = false
    @Published var canSend = false
    @Published var code = ""
    @Published var fingerprint = ""
    @Published private(set) var listenerReady = false
    @Published var identityFile: URL?
    @Published var password = ""
    @Published var workload = "Idle"
    @Published private(set) var measurement: Measurement?
    @Published private(set) var measurements = [String]()
    private var probeID: UInt32 = 0
    private var presentedRevision = 0, presentedFrames = 0
    private var traffic: Int { (displayLink?.traffic ?? 0) + (controlLink?.traffic ?? 0) }

    private var listener: NWListener?
    private var endpoint: NWEndpoint.Host?
    private let openChannel: (NWEndpoint.Host, String) throws -> Channel
    private var displayLink, controlLink: Channel?
    private var candidates = [ObjectIdentifier: Channel]()
    private var approval: HostGrant?
    private var deadline = 0.0, lastBeat = 0.0, lastPing = 0.0, nextAttempt = 0.0
    private var attempts = 0
    private var rtt = 0.0
    private var timer: Timer?
    private var observers = [(NotificationCenter, NSObjectProtocol)]()
    private var display: Display?
    private var capture: DisplayCapture?
    private let makeCapture: () -> DisplayCapture
    private var codec = Codec()
    private let events: RemoteInput
    private var pendingMove: Input?
    private var pacing = Pacing()
    private var busy = false, refresh = false
    private var latest: Frame?
    private var nextSend = 0.0
    private var outstanding: (id: Data, sent: Double, bytes: Int)?
    private var lastImageAck: Double?
    private var inputGeneration: UInt32 = 0
    private var awaitingBaseline = true
    private var imageBytes = 0, frames = 0, mismatches = 0, compared = 0, baselines = 0, misses = 0
    private var lastReport = 0.0, lastFrames = 0, sampleDelay = 0.0
    private let uptime: () -> Double
    private var now: Double { uptime() }

    init(events: RemoteInput = RemoteInput(), makeCapture: @escaping () -> DisplayCapture = { Capture() },
         uptime: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         openChannel: @escaping (NWEndpoint.Host, String) throws -> Channel = { endpoint, pin in
        Link(NWConnection(host: endpoint, port: Link.port, using: try TLS.client(pin)))
    }) {
        self.openChannel = openChannel
        self.events = events
        self.makeCapture = makeCapture
        self.uptime = uptime
        timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name) in [
            (workspace, NSWorkspace.sessionDidResignActiveNotification),
            (workspace, NSWorkspace.willSleepNotification),
            (workspace, NSWorkspace.screensDidSleepNotification),
            (DistributedNotificationCenter.default() as NotificationCenter, Notification.Name("com.apple.screenIsLocked")),
            (NotificationCenter.default, NSApplication.willTerminateNotification)
        ] {
            let item = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.stop("Stopped for lock, sleep or session change.")
            }
            observers.append((center, item))
        }
        let item = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                          object: nil, queue: .main) { [weak self] _ in self?.checkDisplay() }
        observers.append((.default, item))
    }
    deinit {
        timer?.invalidate()
        for (center, observer) in observers { center.removeObserver(observer) }
    }

    func start() {
        guard phase == .idle else { return }
        resetStats()
        do {
            switch mode {
            case .demo:
                phase = .active
                try startCapture()
            case .host:
                guard let identityFile else { throw DesktopError.failed("Select a .p12 host identity.") }
                defer { password = "" }
                let (key, hash) = try TLS.load(identityFile, password: password)
                fingerprint = hash
                let server = try NWListener(using: TLS.server(key), on: Link.port)
                listener = server
                phase = .listening
                status = "Starting listener…"
                server.newConnectionHandler = { [weak self, weak server] conn in
                    guard let self, self.listener === server, server != nil else { conn.cancel(); return }
                    self.accept(conn)
                }
                server.stateUpdateHandler = { [weak self, weak server] state in
                    guard let self, self.listener === server, server != nil else { return }
                    self.listenerChanged(state)
                }
                server.start(queue: .main)
            case .viewer:
                _ = try TLS.client(pin)
                phase = .connecting
                deadline = now + 15
                status = "Resolving private address…"
                let name = host.trimmingCharacters(in: .whitespacesAndNewlines)
                let current = codec
                DispatchQueue.global().async { [weak self] in
                    let result = Result { try Address.resolve(name) }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.codec === current else { return }
                        do { self.endpoint = try result.get(); try self.connect() }
                        catch { self.stop(error.localizedDescription) }
                    }
                }
            }
        } catch { stop(error.localizedDescription) }
    }

    func listenerChanged(_ state: NWListener.State) {
        let port = Link.port.rawValue
        switch state {
        case .waiting(let error):
            listenerReady = false
            if phase == .listening { status = "Waiting to listen on TCP \(port) · \(error.localizedDescription)" }
        case .failed(.posix(.EADDRINUSE)):
            stop("TCP \(port) is already in use. Check for another copy of Mac Remote.")
        case .failed(let error):
            stop("Cannot listen on TCP \(port) · \(error.localizedDescription)")
        case .ready:
            listenerReady = true
            if phase == .listening { status = "Listening on TCP \(port) · Capture off" }
        default: break
        }
    }

    func stop(_ reason: String = "Stopped") {
        phase = .idle
        listener?.cancel()
        listener = nil
        listenerReady = false
        endpoint = nil
        attempts = 0
        closeSession(notify: true)
        status = reason
    }

    private func closeSession(notify: Bool) {
        finishMeasurement(interrupted: true)
        events.releaseAll()
        pendingMove = nil
        capture?.stop()
        capture = nil
        display = nil
        codec = Codec()
        busy = false
        outstanding = nil
        lastImageAck = nil
        latest = nil
        refresh = false
        nextSend = 0
        inputGeneration = 0
        awaitingBaseline = true
        approval = nil
        code = ""
        grant = false
        canSend = false
        control = false
        image = nil
        displayLink?.close(notify: notify)
        controlLink?.close(notify: notify)
        displayLink = nil
        controlLink = nil
        for link in candidates.values { link.close() }
        candidates.removeAll()
        pacing = Pacing()
        lastPing = 0
        rtt = 0
    }

    private func lost(_ reason: String) {
        guard phase != .idle && phase != .retrying else { return }
        closeSession(notify: false)
        if mode == .host, listener != nil {
            phase = .listening
            status = "Disconnected · \(reason) · " + (listenerReady ? "Listening for new approval" : "Waiting for network")
        } else if mode == .viewer, endpoint != nil, attempts < 5 {
            phase = .retrying
            let delay = 1 << attempts
            nextAttempt = now + Double(delay)
            attempts += 1
            status = "Disconnected · \(reason) · Retrying in \(delay)s"
        } else { stop("Disconnected · \(reason)") }
    }

    private func configure(_ link: Channel) {
        link.failure = { [weak self, weak link] reason in
            guard let self, let link else { return }
            if self.candidates.removeValue(forKey: ObjectIdentifier(link)) == nil { self.lost(reason) }
        }
        link.pathChanged = { [weak self, weak link] in
            guard let self, let link, self.phase == .active,
                  link === self.displayLink || link === self.controlLink else { return }
            if self.mode == .host { self.requireBaseline() }
            else {
                self.release()
                self.awaitingBaseline = true
                self.canSend = false
                self.status = "Checking display after network change…"
                self.controlLink?.send(.refresh)
            }
        }
        link.receive = { [weak self, weak link] kind, data in
            guard let self, let link else { return }
            if self.candidates[ObjectIdentifier(link)] != nil {
                try self.identify(link, kind, data)
            } else if kind == .end {
                self.stop("Peer ended or declined the session.")
                return
            } else if link === self.displayLink {
                if kind == .image, self.mode == .viewer, self.phase == .active {
                    self.decode(data, link: link)
                    return
                }
                try self.displayMessage(kind, data)
            } else if link === self.controlLink {
                try self.controlMessage(kind, data)
            } else { throw DesktopError.invalid }
            link.next()
        }
    }

    private func accept(_ connection: NWConnection) {
        guard phase == .listening || phase == .binding, candidates.count < 4,
              case .hostPort(let address, _) = connection.endpoint, Address.allowed(address)
        else { connection.cancel(); return }
        register(Link(connection))
    }

    func register(_ link: Channel) {
        guard mode == .host, phase == .listening || phase == .binding else { link.close(); return }
        candidates[ObjectIdentifier(link)] = link
        configure(link)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak link] in
            guard let link else { return }
            self?.candidates.removeValue(forKey: ObjectIdentifier(link))?.close()
        }
        link.start()
    }

    private func identify(_ link: Channel, _ kind: Message, _ data: Data) throws {
        if kind == .request, phase == .listening, displayLink == nil {
            displayLink = link
            phase = .pending
            grant = false
            deadline = now + 60
            var value = Data()
            value.put(UInt32.random(in: 100000...999999))
            code = String(try value.word(0))
            status = "Verify code with viewer at \(link.peer) before approving."
            link.send(.challenge, value)
        } else if kind == .bind, phase == .binding, approval != nil, controlLink == nil {
            try approval?.bind(data)
            controlLink = link
            phase = .active
            lastBeat = now
            link.send(.ready, Data([control ? 1 : 0]))
            status = "Waiting for viewer readiness…"
        } else { throw DesktopError.invalid }
        candidates.removeValue(forKey: ObjectIdentifier(link))
    }

    func approve() {
        guard mode == .host, phase == .pending, let displayLink else { return }
        if grant && !events.authorized() {
            _ = CGRequestPostEventAccess()
            grant = false
            status = "Input permission needed. Enable Accessibility or approve view-only."
            return
        }
        do { approval = try HostGrant(control: grant) }
        catch { stop(error.localizedDescription); return }
        guard let secret = approval?.token else { stop("Missing session token."); return }
        control = grant
        phase = .binding
        deadline = now + 15
        status = "Approved · Waiting for control connection…"
        displayLink.send(.approved, secret)
    }

    private func connect(binding secret: Data? = nil) throws {
        guard let endpoint else { throw DesktopError.invalid }
        let link = try openChannel(endpoint, pin)
        configure(link)
        deadline = now + 15
        if let secret {
            phase = .binding
            controlLink = link
            link.ready = { [weak link] in link?.send(.bind, secret); link?.ready = nil }
            status = "Approved · Binding control connection…"
        } else {
            phase = .connecting
            displayLink = link
            link.ready = { [weak link] in link?.send(.request) }
            status = "Connecting to \(endpoint)…"
        }
        link.start()
    }

    private func displayMessage(_ kind: Message, _ data: Data) throws {
        switch (mode, phase, kind) {
        case (.viewer, .connecting, .challenge):
            phase = .pending
            deadline = now + 65
            code = String(try data.word(0))
            status = "Read code to host · Waiting for approval"
        case (.viewer, .pending, .approved):
            try connect(binding: data)
        case (.host, .active, .ack):
            guard let pending = outstanding, pending.id == data else { throw DesktopError.invalid }
            outstanding = nil
            let scale = pacing.scale
            let acknowledged = now
            lastImageAck = acknowledged
            pacing.observe(bytes: pending.bytes, delay: acknowledged - pending.sent, rtt: rtt,
                           allowRescale: !events.hasHeldInput)
            if scale != pacing.scale { try startCapture() }
            else if !refresh && latest != nil { try approval?.acknowledge(data.word(0)) }
        case (.host, .active, .refresh):
            outstanding = nil
            requireBaseline()
        default: throw DesktopError.invalid
        }
    }

    private func controlMessage(_ kind: Message, _ data: Data) throws {
        if phase == .binding, mode == .viewer, kind == .ready {
            control = data.first == 1
            phase = .active
            displayLink?.acceptsImages = true
            lastBeat = now
            status = "Waiting for first image…"
            // The two connections are independently ordered. Allow the host to send only after this.
            controlLink?.send(.refresh)
            return
        }
        guard phase == .active else { throw DesktopError.invalid }
        // A delayed callback can run before the timeout timer on a busy main queue.
        guard now - lastBeat <= 6 else { lost("Heartbeat timeout."); return }
        switch kind {
        case .ping: controlLink?.send(.pong, data)
        case .pong:
            let timestamp = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
            let time = Double(timestamp) / 1e9
            guard abs(time - lastPing) < 0.00001 else { return }
            lastBeat = now
            rtt = now - time
            measurement?.heartbeat(rtt)
        case .refresh where mode == .host:
            if capture == nil { try startCapture() } else { requireBaseline() }
        case .ack where mode == .host: try displayMessage(.ack, data)
        case .release where mode == .host: events.releaseAll()
        case .input where mode == .host && control:
            let event = try JSONDecoder().decode(Input.self, from: data)
            guard approval?.permits(event) == true, let display else { return }
            // End sharing if permission is revoked between timer ticks.
            // Propagating the error to Link would trigger network recovery.
            do { try events.post(event, in: display.bounds) }
            catch { stop(error.localizedDescription); return }
            if event.kind == .keyDown, let id = event.probe {
                var receipt = Data()
                receipt.put(id)
                receipt.put(UInt32(outstanding?.bytes ?? 0))
                controlLink?.send(.posted, receipt)
            }
        case .posted where mode == .viewer && control:
            try measurement?.posted(id: data.word(0), now: now, outstandingBytes: data.word(4))
        default: throw DesktopError.invalid
        }
    }

    func send(_ input: Input) {
        guard mode == .viewer, phase == .active, canSend, control, input.valid else { return }
        var input = input
        input.generation = inputGeneration
        if input.kind == .move { pendingMove = input; return }
        flushMove()
        if input.kind == .keyDown, let measurement {
            probeID &+= 1
            input.probe = measurement.keyDown(id: probeID, now: now)
        }
        if let packet = try? JSONEncoder().encode(input) { controlLink?.send(.input, packet) }
    }
    private func flushMove() {
        if let move = pendingMove, let packet = try? JSONEncoder().encode(move) { controlLink?.send(.input, packet) }
        pendingMove = nil
    }
    func release() {
        pendingMove = nil
        if mode == .viewer, control { controlLink?.send(.release) }
    }
}

extension Session {
    private func checkDisplay() {
        displays = Display.all()
        guard let display, phase == .active else { return }
        if displays.first(where: { $0.id == selected }) != display {
            do { try startCapture() } catch { stop(error.localizedDescription) }
        }
    }

    private func suspendInput() {
        approval?.suspend()
        events.releaseAll()
    }

    private func requireBaseline() {
        suspendInput()
        refresh = true
    }

    private func startCapture() throws {
        guard mode == .demo || (mode == .host && approval?.bound == true && phase == .active)
        else { throw DesktopError.invalid }
        guard let monitor = displays.first(where: { $0.id == selected }) else {
            throw DesktopError.failed("Selected display unavailable.")
        }
        let grid = try monitor.grid(native: native, scale: pacing.scale)
        capture?.stop()
        latest = nil
        lastImageAck = nil
        display = monitor
        requireBaseline()
        let source = makeCapture()
        capture = source
        status = mode == .demo ? "Starting local capture…" : "Sharing · \(control ? "Control granted" : "View only")"
        source.failed = { [weak self, weak source] reason in
            guard let self, let source, self.capture === source else { return }
            self.stop(reason)
        }
        Task { @MainActor [weak self] in
            guard self?.capture === source else { return }
            do { try await source.start(monitor, grid: grid) }
            catch { source.failed?(error.localizedDescription) }
        }
    }

    private func tick() {
        switch phase {
        case .idle, .listening: return
        case .connecting, .binding, .pending:
            if now > deadline { lost("Connection or approval timed out.") }
            return
        case .retrying:
            if now >= nextAttempt {
                do { try connect() } catch { stop(error.localizedDescription) }
            }
            return
        case .active: break
        }
        if mode != .demo {
            if now - lastBeat > 6 { lost("Heartbeat timeout."); return }
            if now - lastPing >= 1 && (lastBeat >= lastPing || now - lastPing >= 3) {
                lastPing = now
                var time = UInt64(lastPing * 1e9).bigEndian
                controlLink?.send(.ping, withUnsafeBytes(of: &time) { Data($0) })
            }
            if let outstanding, now - outstanding.sent > 45 { lost("Image acknowledgment timeout."); return }
            if mode == .host, control, !events.authorized() {
                stop("Input permission revoked."); return
            }
            flushMove()
        }
        if now - lastReport >= 1 {
            if let capture, !capture.authorized {
                stop("Screen recording permission unavailable."); return
            }
            report()
        }
        guard phase == .active, !busy, outstanding == nil, now >= nextSend, let capture else { return }
        var pending = capture.take()
        if refresh {
            if pending == nil, let latest { pending = Sample(frame: latest, dirty: nil, time: now) }
            pending?.dirty = nil
        }
        guard let sample = pending else {
            if mode == .host, !refresh, !events.hasHeldInput, let lastImageAck,
               pacing.recoverIdleScale(quietFor: now - lastImageAck) {
                do { try startCapture() } catch { stop(error.localizedDescription) }
            }
            return
        }
        // Resize invalidates the pointer mapping. Missing damage metadata only
        // requires new pixels, so keep the old grant until the ordered ACK.
        if let latest, latest.grid != sample.frame.grid { suspendInput() }
        latest = sample.frame
        refresh = false
        busy = true
        let started = now
        let local = mode == .demo
        let current = codec
        current.worker.async { [weak self] in
            let result = Result { () -> (Update?, Frame?, Int, Int) in
                let update = try current.encoder.encode(sample.frame, dirty: sample.dirty)
                var diff = 0
                if local {
                    if let update { try current.decoder.apply(update.packet) }
                    guard let image = current.decoder.image else { throw DesktopError.invalid }
                    diff = try image.differences(from: sample.frame)
                }
                return (update, current.decoder.image, diff, current.encoder.metadataMisses)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.codec === current else { return }
                self.busy = false
                guard self.capture === capture else { return }
                do {
                    let (batch, image, diff, misses) = try result.get()
                    self.compared += 1
                    self.mismatches += diff
                    self.misses = misses
                    self.sampleDelay = (self.now - sample.time) * 1000
                    if local {
                        self.status = "\(self.workload) · \(sample.frame.grid.width) × \(sample.frame.grid.height) · sRGB"
                        if let image, batch != nil {
                            self.changed = current.decoder.changed
                            self.revision += 1
                            self.image = image
                        }
                    }
                    guard let batch else { return }
                    self.frames += 1
                    if batch.baseline { self.baselines += 1 }
                    self.imageBytes += batch.packet.count
                    if !local {
                        let size = batch.packet.count + 5
                        self.pacing.budget = self.budget
                        let sent = self.now
                        // ScreenCaptureKit already caps the source at 30 fps. Don't skip a
                        // capture because a timer fired slightly early at full quality.
                        let frameDeadline = self.pacing.fps == 30 ? sent : started + 1 / Double(self.pacing.fps)
                        self.nextSend = max(frameDeadline, sent + self.pacing.budgetInterval(bytes: size))
                        self.outstanding = (batch.packet.subdata(in: 4..<12), sent, size)
                        self.displayLink?.send(.image, batch.packet)
                    }
                } catch { self.stop(error.localizedDescription) }
            }
        }
    }

    private func decode(_ data: Data, link: Channel) {
        let current = codec
        current.worker.async { [weak self] in
            let result = Result { try current.decoder.apply(data) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.codec === current, self.displayLink === link else { return }
                switch result {
                case .success(let frame):
                    if current.decoder.sequence == 0 {
                        if self.image?.grid == frame.grid && !self.awaitingBaseline {
                            // Deliver the last move before the ACK switches input generations.
                            self.flushMove()
                            guard self.displayLink === link else { return }
                        } else {
                            self.pendingMove = nil
                        }
                        self.awaitingBaseline = false
                    }
                    if self.awaitingBaseline {
                        // A delta already in flight must drain before the host can send the baseline.
                        self.controlLink?.send(.ack, data.subdata(in: 4..<12))
                        link.next()
                        return
                    }
                    self.attempts = 0
                    self.changed = current.decoder.changed
                    self.revision += 1
                    self.image = frame
                    self.measurement?.decoded(frame.grid)
                    self.inputGeneration = current.decoder.generation
                    self.controlLink?.send(.ack, data.subdata(in: 4..<12))
                    self.canSend = self.control
                    self.status = "\(self.control ? "Control granted" : "View only") · \(frame.grid.width) × \(frame.grid.height)"
                case .failure(DesktopError.needBaseline):
                    self.release()
                    self.awaitingBaseline = true
                    self.canSend = false
                    self.image = nil
                    self.status = "Resynchronizing…"
                    link.send(.refresh)
                case .failure(let error):
                    self.stop(error.localizedDescription)
                    return
                }
                link.next()
            }
        }
    }

    func beginMeasurement() {
        guard mode == .viewer, phase == .active, !awaitingBaseline, let image, measurement == nil else { return }
        measurement = Measurement(workload: workload, start: now, bytes: traffic, grid: image.grid, revision: revision)
    }

    func finishMeasurement(interrupted: Bool = false) {
        guard let current = measurement else { return }
        measurements.append(current.row(end: now, bytes: traffic, interrupted: interrupted))
        measurement = nil
    }

    func presented(_ number: Int) {
        guard mode == .viewer, phase == .active, number > presentedRevision, number <= revision else { return }
        presentedRevision = number
        presentedFrames += 1
        measurement?.displayed(revision: number)
    }

    func resetStats() {
        presentedRevision = revision
        presentedFrames = 0
        imageBytes = 0; frames = 0; lastFrames = 0; compared = 0
        baselines = 0; mismatches = 0; misses = 0
        stats = ""
        lastReport = now
    }

    private func report() {
        let count = mode == .viewer ? presentedFrames : frames
        let fps = Double(count - lastFrames) / max(now - lastReport, 0.001)
        lastReport = now
        lastFrames = count
        if mode == .demo {
            stats = "\(compared) compared · \(mismatches) differing pixels · \(frames) updates · \(baselines) full · \(imageBytes) bytes · \(misses) metadata misses"
        } else {
            let unit = mode == .viewer ? "presented fps" : "sent fps"
            stats = String(format: "%.1f %@ · %.0f ms RTT · %.2f MB app traffic", fps, unit, 1000 * rtt, Double(traffic) / 1e6)
            if let measurement { stats += " · Measuring \(measurement.workload) · \(Int(now - measurement.start))s" }
            if mode == .host {
                stats += String(format: " · %.2f Mbps acknowledged · %.0f ms ACK minus RTT · %.0f ms capture to encode · %.0f%% scale",
                                pacing.mbps, pacing.queueMS, sampleDelay, pacing.scale * 100)
            }
        }
    }
}
