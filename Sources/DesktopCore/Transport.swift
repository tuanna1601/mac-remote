import CryptoKit
import Foundation
import Network
import Security

package enum TLS {
    package static func fingerprint(_ certificate: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02X", $0) }.joined()
    }
    package static func load(_ file: URL, password: String) throws -> (SecIdentity, String) {
        var items: CFArray?
        var options: [String: Any] = [kSecImportExportPassphrase as String: password]
        if #available(macOS 15, *) { options[kSecImportToMemoryOnly as String] = true }
        let status = SecPKCS12Import(try Data(contentsOf: file) as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let item = first[kSecImportItemIdentity as String] else {
            throw DesktopError.failed("Cannot import host identity (\(status)). Check file and password.")
        }
        let identity = item as! SecIdentity
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { throw DesktopError.invalid }
        return (identity, fingerprint(cert))
    }

    package static func server(_ identity: SecIdentity) throws -> NWParameters {
        let tls = NWProtocolTLS.Options()
        guard let local = sec_identity_create(identity) else { throw DesktopError.invalid }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
        return parameters(tls)
    }
    package static func normalize(_ pin: String) throws -> String {
        let expected = pin.replacingOccurrences(of: ":", with: "").filter { !$0.isWhitespace }.uppercased()
        guard expected.count == 64, expected.allSatisfy(\.isHexDigit) else {
            throw DesktopError.failed("Paste the host's SHA-256 certificate fingerprint.")
        }
        return expected
    }
    package static func matches(_ peer: SecTrust, expected: String) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(peer) as? [SecCertificate], let leaf = chain.first else {
            return false
        }
        return fingerprint(leaf) == expected
    }
    package static func client(_ pin: String) throws -> NWParameters {
        let expected = try normalize(pin)
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let peer = sec_trust_copy_ref(trust).takeRetainedValue()
            complete(matches(peer, expected: expected))
        }, .global())
        return parameters(tls)
    }
    private static func parameters(_ tls: NWProtocolTLS.Options) -> NWParameters {
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: tls, tcp: tcp)
    }
}

// All callbacks and state transitions run on the main queue. A receiver explicitly
// resumes after each message, so no next image is buffered during decoding.
package final class Link {
    package static let port = NWEndpoint.Port(rawValue: 49431)!
    private let connection: NWConnection
    package var peer: String { "\(connection.endpoint)" }
    package var receive: ((Message, Data) throws -> Void)?
    package var failure: ((String) -> Void)?
    package var ready: (() -> Void)?
    package var pathChanged: (() -> Void)?
    package var acceptsImages = false
    package private(set) var traffic = 0
    package private(set) var queued = 0
    private var closed = false
    private var established = false

    package init(_ connection: NWConnection) { self.connection = connection }

    // Network.framework can report a refusal as waiting instead of failed.
    // Use the session's bounded retry schedule for an initial refusal only.
    package static func connectionFailure(_ state: NWConnection.State, established: Bool, peer: String) -> String? {
        switch state {
        case .waiting where established: return nil
        case .waiting(.posix(.ECONNREFUSED)), .failed(.posix(.ECONNREFUSED)):
            return "Connection refused by \(peer). Check the address and click Listen in Share on the host."
        case .failed(let error): return error.localizedDescription
        case .cancelled: return "Connection closed."
        default: return nil
        }
    }

    package func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            if let reason = Self.connectionFailure(state, established: self.established, peer: self.peer) {
                self.fail(reason)
            } else if case .ready = state {
                guard !self.established else { self.pathChanged?(); return }
                self.established = true
                self.ready?()
                self.next()
            }
        }
        connection.pathUpdateHandler = { [weak self] _ in
            if self?.established == true { self?.pathChanged?() }
        }
        connection.start(queue: .main)
    }
    package func send(_ kind: Message, _ data: Data = Data()) {
        guard !closed else { return }
        guard kind.permits(data.count), queued < 256 * 1024 else { fail("Send queue full or invalid packet."); return }
        var packet = Data([kind.rawValue])
        packet.put(UInt32(data.count))
        packet.append(data)
        let size = packet.count
        traffic += size
        queued += size
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queued -= size
            if let error { self.fail(error.localizedDescription) }
        })
    }
    package func next() {
        read(5) { [weak self] header in
            guard let self, let kind = Message(rawValue: header[header.startIndex]) else { throw DesktopError.invalid }
            let size = Int(try header.word(1))
            guard kind.permits(size), kind != .image || self.acceptsImages else { throw DesktopError.invalid }
            if size == 0 { try self.receive?(kind, Data()) }
            else { self.read(size) { [weak self] payload in try self?.receive?(kind, payload) } }
        }
    }
    private func read(_ length: Int, _ done: @escaping (Data) throws -> Void) {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, error in
            guard let self, !self.closed else { return }
            guard error == nil, let data, data.count == length else {
                self.fail(error?.localizedDescription ?? "Connection closed."); return
            }
            self.traffic += length
            do { try done(data) } catch { self.fail(error.localizedDescription) }
        }
    }
    private func fail(_ reason: String) {
        if !closed { failure?(reason); close() }
    }
    package func close(notify: Bool = false) {
        guard !closed else { return }
        closed = true
        failure = nil; receive = nil; ready = nil; pathChanged = nil
        if notify && established {
            let conn = connection
            conn.send(content: Data([Message.end.rawValue, 0, 0, 0, 0]), completion: .contentProcessed { _ in conn.cancel() })
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { conn.cancel() }
        } else { connection.cancel() }
    }
}
