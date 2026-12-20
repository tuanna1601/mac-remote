import Foundation
import CoreGraphics
import Network
import Security

// A grant belongs to one approved display connection. Binding consumes its secret.
package struct HostGrant {
    private var secret: Data?
    private let control: Bool
    package private(set) var bound = false
    private var generation: UInt32?

    package init(control: Bool) throws {
        var bytes = Data(count: 32)
        guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess
        else { throw DesktopError.failed("Unable to generate session token.") }
        secret = bytes
        self.control = control
    }
    package var token: Data? { secret }
    package mutating func bind(_ candidate: Data) throws {
        guard !bound, let secret, secret == candidate else { throw DesktopError.invalid }
        self.secret = nil
        bound = true
    }
    package mutating func suspend() { generation = nil }
    package mutating func acknowledge(_ value: UInt32) {
        if bound && value != 0 { generation = value }
    }
    package func permits(_ event: Input) -> Bool {
        bound && control && generation == event.generation && event.valid
    }
}

package enum Message: UInt8 {
    case request = 1, challenge, approved, bind, ready, image, ack, refresh, ping, pong, input, end, release, posted

    package func permits(_ size: Int) -> Bool {
        switch self {
        case .image: return (37...Update.limit).contains(size)
        case .approved, .bind: return size == 32
        case .challenge: return size == 4
        case .ack, .ping, .pong, .posted: return size == 8
        case .input: return (1...1024).contains(size)
        case .ready: return size == 1
        default: return size == 0
        }
    }
}

package struct Input: Codable {
    package enum Kind: String, Codable { case move, down, up, scroll, keyDown, keyUp, flags }
    package var kind: Kind
    package var x, y: Double
    package var code, dx, dy, clicks: Int
    package var flags: UInt64
    package var generation: UInt32
    package var probe: UInt32?

    package init(_ kind: Kind, x: Double = 0, y: Double = 0, code: Int = 0, dx: Int = 0,
                 dy: Int = 0, clicks: Int = 1, flags: UInt64 = 0, generation: UInt32 = 0) {
        self.kind = kind; self.x = x; self.y = y; self.code = code
        self.dx = dx; self.dy = dy; self.clicks = clicks; self.flags = flags; self.generation = generation
    }
    package var valid: Bool {
        (0...1).contains(x) && (0...1).contains(y) && (0...127).contains(code) &&
        (-10000...10000).contains(dx) && (-10000...10000).contains(dy) &&
        (1...3).contains(clicks) && (!(kind == .down || kind == .up) || code <= 2)
    }

    package static func fit(_ size: CGSize, in bounds: CGRect) -> CGRect {
        let factor = min(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * factor, h = size.height * factor
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }

    package func point(in bounds: CGRect) -> CGPoint {
        CGPoint(x: bounds.minX + min(x * bounds.width, max(0, bounds.width - 1)),
                y: bounds.minY + min(y * bounds.height, max(0, bounds.height - 1)))
    }
}

package struct Pacing {
    package init() {}
    package private(set) var fps = 30
    package private(set) var scale = 1.0
    package private(set) var mbps = 0.0
    package private(set) var queueMS = 0.0
    private var good = 0, bad = 0
    package var budget = 0.0
    package func budgetInterval(bytes: Int) -> Double {
        budget > 0 ? Double(bytes) * 8 / (budget * 1e6) : 0
    }
    package func interval(bytes: Int) -> Double {
        max(1 / Double(fps), budgetInterval(bytes: bytes))
    }
    // Idle capture emits no updates, so acknowledgment-based recovery alone can
    // leave the viewer permanently downscaled after motion stops.
    package mutating func recoverIdleScale(quietFor seconds: Double) -> Bool {
        guard scale < 1, seconds >= 2 else { return false }
        good = 0
        bad = 0
        scale = min(1, scale + 0.25)
        return true
    }

    package mutating func observe(bytes: Int, delay: Double, rtt: Double, allowRescale: Bool = true) {
        let transfer = max(0.001, delay - rtt)
        queueMS = transfer * 1000
        mbps = Double(bytes) * 8 / max(0.001, delay) / 1e6
        let congested = transfer > 0.12 || interval(bytes: bytes) > 0.15
        if congested {
            // Intermittent retransmissions should slow recovery without blocking it forever.
            bad += 1; good = max(0, good - 2)
            if bad >= 3 {
                good = 0
                if fps > 8 { fps = max(8, fps / 2) }
                else if allowRescale { scale = max(0.5, scale - 0.25) }
                bad = 0
            }
        } else {
            good += 1; bad = 0
            if good >= 90 {
                if scale == 1 { fps = min(30, fps + 2) }
                else if allowRescale { scale += 0.25 }
                good = 0
            }
        }
    }
}

package enum Address {
    // Show addresses assigned to this Mac without contacting a discovery service.
    package static func localHosts() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var hosts = Set<String>()
        var node: UnsafeMutablePointer<ifaddrs>? = first
        while let current = node {
            let entry = current.pointee
            node = entry.ifa_next
            guard entry.ifa_flags & UInt32(IFF_UP | IFF_LOOPBACK) == UInt32(IFF_UP),
                  let addr = entry.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(addr.pointee.sa_family)) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let name = String(cString: buffer)
            if shareable(NWEndpoint.Host(name)) { hosts.insert(name) }
        }
        return hosts.sorted()
    }

    // Loopback belongs to the viewer itself. Link-local scopes can differ on the two Macs.
    package static func shareable(_ host: NWEndpoint.Host) -> Bool {
        guard allowed(host) else { return false }
        switch host {
        case .ipv4(let ip): return !ip.isLoopback && !ip.isLinkLocal
        case .ipv6(let ip): return !ip.isLoopback && !ip.isLinkLocal
        default: return false
        }
    }

    // Resolve once, then pass a numeric endpoint to Network.framework, including on retries.
    package static func resolve(_ name: String) throws -> NWEndpoint.Host {
        var info: UnsafeMutablePointer<addrinfo>?
        guard !name.isEmpty, !name.utf8.contains(0), getaddrinfo(name, nil, nil, &info) == 0, let first = info
        else { throw DesktopError.failed("Unable to resolve host.") }
        defer { freeaddrinfo(first) }
        var node = info
        while let current = node {
            let addr = current.pointee
            node = addr.ai_next
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr.ai_addr, addr.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let host = NWEndpoint.Host(String(cString: buffer))
            if allowed(host) { return host }
        }
        throw DesktopError.failed("Use a LAN or VPN address. Public destinations are disabled.")
    }

    package static func allowed(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let ip):
            let b = [UInt8](ip.rawValue)
            return b[0] == 10 || b[0] == 127 || (b[0] == 192 && b[1] == 168)
                || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 100 && (64...127).contains(b[1]))
                || (b[0] == 169 && b[1] == 254)
        case .ipv6(let ip):
            let b = [UInt8](ip.rawValue)
            return ip == .loopback || b[0] & 0xfe == 0xfc || (b[0] == 0xfe && b[1] & 0xc0 == 0x80)
        default: return false
        }
    }
}
