import DesktopCore
import Foundation
import Network
import Security
import XCTest

final class TransportTests: XCTestCase {
    func testHostAddressSuggestions() throws {
        for name in ["192.168.5.11", "100.74.8.9", "fd7a:115c:a1e0::a"] {
            XCTAssertTrue(Address.shareable(try Address.resolve(name)))
        }
        for name in ["127.0.0.1", "::1", "fe80::1", "169.254.1.2", "203.0.113.1", "2001:db8::1"] {
            XCTAssertFalse(Address.shareable(NWEndpoint.Host(name)))
        }
        let local = Address.localHosts()
        XCTAssertEqual(Set(local).sorted(), local)
        for name in local { XCTAssertTrue(Address.shareable(try Address.resolve(name))) }
    }

    func testInitialRefusalUsesSessionBackoffButHandoffsCanRecover() throws {
        let peer = "192.168.5.11:49431"
        let refusal = NWError.posix(.ECONNREFUSED)
        let reason = try XCTUnwrap(Link.connectionFailure(.waiting(refusal), established: false, peer: peer))
        XCTAssertTrue(reason.contains(peer))
        XCTAssertTrue(reason.contains("Listen"))
        XCTAssertEqual(Link.connectionFailure(.failed(refusal), established: false, peer: peer), reason)
        XCTAssertNil(Link.connectionFailure(.waiting(refusal), established: true, peer: peer))
        XCTAssertNil(Link.connectionFailure(.waiting(.posix(.ENETDOWN)), established: false, peer: peer))
    }

    func testApprovalScopeAndReplay() throws {
        let event = Input(.keyDown, code: 27, generation: 3)
        var grant = try HostGrant(control: true)
        let token = try XCTUnwrap(grant.token)
        XCTAssertEqual(token.count, 32)
        grant.acknowledge(3)
        XCTAssertFalse(grant.permits(event))
        XCTAssertThrowsError(try grant.bind(Data(repeating: 0, count: 32)))
        XCTAssertFalse(grant.bound)
        try grant.bind(token)
        XCTAssertTrue(grant.bound)
        XCTAssertNil(grant.token)
        XCTAssertThrowsError(try grant.bind(token))
        XCTAssertFalse(grant.permits(event))
        grant.acknowledge(3)
        XCTAssertTrue(grant.permits(event))
        XCTAssertFalse(grant.permits(Input(.down, code: 9, generation: 3)))
        grant.suspend()
        XCTAssertFalse(grant.permits(event))
        grant.acknowledge(4)
        XCTAssertFalse(grant.permits(event))
        var next = try HostGrant(control: false)
        XCTAssertThrowsError(try next.bind(token))
        let fresh = try XCTUnwrap(next.token)
        try next.bind(fresh)
        next.acknowledge(3)
        XCTAssertFalse(next.permits(event))
    }

    private func identity() throws -> (SecIdentity, String) {
        // Only run where SecPKCS12Import can avoid persistent keychain changes.
        guard #available(macOS 15, *) else { throw XCTSkip("Memory-only PKCS#12 import requires macOS 15.") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        func openssl(_ arguments: [String]) throws {
            let process = Process()
            process.currentDirectoryURL = root
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus != 0 { throw DesktopError.failed("Test certificate generation failed.") }
        }
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes", "-days", "1",
                     "-subj", "/CN=loopback/", "-keyout", "key", "-out", "cert"])
        try openssl(["pkcs12", "-export", "-inkey", "key", "-in", "cert", "-out", "test.p12", "-passout", "pass:test"])
        return try TLS.load(root.appendingPathComponent("test.p12"), password: "test")
    }

    func testCertificatePin() throws {
        let (key, pin) = try identity()
        var cert: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(key, &cert), errSecSuccess)
        var peer: SecTrust?
        let leaf = try XCTUnwrap(cert)
        XCTAssertEqual(SecTrustCreateWithCertificates(leaf, SecPolicyCreateBasicX509(), &peer), errSecSuccess)
        let trust = try XCTUnwrap(peer)
        let formatted = pin.lowercased().map(String.init).joined(separator: ":")
        XCTAssertTrue(try TLS.matches(trust, expected: TLS.normalize(formatted)))
        let (_, other) = try identity()
        XCTAssertFalse(TLS.matches(trust, expected: other))
    }

    private final class ListenerState {
        var inbound: [Link] = []
        var requests = 0
        var error: NWError?
    }

    @MainActor func testPinnedLoopback() throws {
        let (key, pin) = try identity()
        let parameters = try TLS.server(key)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let server = try NWListener(using: parameters)
        let result = ListenerState()
        let listening = expectation(description: "listener")
        server.stateUpdateHandler = { state in
            switch state {
            case .ready: listening.fulfill()
            case .failed(let error): result.error = error; listening.fulfill()
            default: break
            }
        }
        server.newConnectionHandler = { conn in
            let link = Link(conn)
            result.inbound.append(link)
            link.receive = { [weak link] kind, data in
                XCTAssertEqual(kind, .request)
                result.requests += 1
                link?.send(.approved, Data(repeating: 17, count: 32))
            }
            link.start()
        }
        server.start(queue: .main)
        defer { server.cancel(); result.inbound.forEach { $0.close() } }
        wait(for: [listening], timeout: 4)
        if case .posix(.EPERM)? = result.error { throw XCTSkip("Loopback listener denied by sandbox (EPERM)") }
        if let error = result.error { throw error }
        let port = try XCTUnwrap(server.port)
        let received = expectation(description: "approved channel payload")
        let rejected = expectation(description: "pin mismatch")
        let client = Link(NWConnection(host: .ipv4(.loopback), port: port, using: try TLS.client(pin)))
        let wrong = Link(NWConnection(host: .ipv4(.loopback), port: port, using: try TLS.client(String(repeating: "0", count: 64))))
        defer { client.close(); wrong.close() }
        client.ready = { [weak client] in client?.send(.request) }
        client.failure = { error in XCTFail(error) }
        client.receive = { kind, data in
            XCTAssertEqual(kind, .approved)
            XCTAssertEqual(data, Data(repeating: 17, count: 32))
            received.fulfill()
        }
        wrong.ready = { XCTFail("Mismatched certificate accepted") }
        wrong.failure = { _ in rejected.fulfill() }
        client.start()
        wrong.start()
        wait(for: [received, rejected], timeout: 8)
        XCTAssertEqual(result.requests, 1)
        XCTAssertEqual(client.traffic, 42)
    }
}
