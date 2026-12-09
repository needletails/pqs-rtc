//
//  TurnTLSCertificateVerifier.swift
//  pqs-rtc
//
//  TURN over TLS (`turns:`) with the platform's trusted roots.
//
//  WebRTC checks a TURN server's certificate against a root list compiled into the
//  library, which has no Let's Encrypt root, so a `turns:` server with a Let's Encrypt
//  certificate is refused. When that built-in check fails, WebRTC asks this verifier,
//  handing it only the server's own (leaf) certificate: no chain and no host name, so the
//  certificate cannot be validated from what WebRTC provides.
//
//  So the system validates it instead. For each `turns:` server the verifier opens its own
//  TLS connection with Network.framework, which checks the chain against the system's
//  roots and the host name, and records the certificate that server presented. WebRTC's
//  connection is accepted only if it presents exactly that certificate. WebRTC still
//  checks the host name itself after the handshake.
//

#if canImport(WebRTC) && !os(Android)
import Foundation
import Network
import Security
import WebRTC

final class TurnTLSCertificateVerifier: NSObject, RTCSSLCertificateVerifier, @unchecked Sendable {
    /// Fetches the certificate a server presents on a system-validated TLS connection;
    /// calls back with nil when the connection or its validation fails.
    typealias LeafFetcher = @Sendable (_ host: String, _ port: UInt16, _ done: @escaping @Sendable (Data?) -> Void) -> Void

    /// How long WebRTC's handshake waits for the system-validated connections to finish.
    static let timeout: TimeInterval = 4

    private let condition = NSCondition()
    private var validatedLeaves = Set<Data>()
    private var pending: Int

    init(iceServerURLs: [String], fetchLeaf: @escaping LeafFetcher = TurnTLSCertificateVerifier.fetchValidatedLeaf) {
        let endpoints = Self.turnsEndpoints(in: iceServerURLs)
        pending = endpoints.count
        super.init()
        for endpoint in endpoints {
            fetchLeaf(endpoint.host, endpoint.port) { [self] leaf in
                condition.lock()
                if let leaf { validatedLeaves.insert(leaf) }
                pending -= 1
                condition.broadcast()
                condition.unlock()
            }
        }
    }

    func verify(_ derCertificate: Data) -> Bool {
        let deadline = Date().addingTimeInterval(Self.timeout)
        condition.lock()
        defer { condition.unlock() }
        while !validatedLeaves.contains(derCertificate), pending > 0 {
            if !condition.wait(until: deadline) { break }
        }
        return validatedLeaves.contains(derCertificate)
    }

    /// Host and port of each `turns:` URL (default port 5349).
    static func turnsEndpoints(in urls: [String]) -> [(host: String, port: UInt16)] {
        var seen = Set<String>()
        return urls.compactMap { url -> (host: String, port: UInt16)? in
            guard url.lowercased().hasPrefix("turns:") else { return nil }
            var rest = String(url.dropFirst("turns:".count))
            if let query = rest.firstIndex(of: "?") { rest = String(rest[..<query]) }
            var host = rest
            var port: UInt16 = 5349
            if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                host = String(rest[rest.index(after: rest.startIndex)..<close])
                let tail = rest[rest.index(after: close)...]
                if tail.hasPrefix(":"), let parsed = UInt16(tail.dropFirst()) { port = parsed }
            } else if let colon = rest.lastIndex(of: ":") {
                guard let parsed = UInt16(rest[rest.index(after: colon)...]) else { return nil }
                host = String(rest[..<colon])
                port = parsed
            }
            guard !host.isEmpty, seen.insert("\(host):\(port)").inserted else { return nil }
            return (host, port)
        }
    }

    /// Opens a TLS connection the system validates (chain and host name) and reports the
    /// certificate the server presented.
    static let fetchValidatedLeaf: LeafFetcher = { host, port, done in
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return done(nil) }
        let queue = DispatchQueue(label: "pqsrtc.turn-tls-leaf")
        let tls = NWProtocolTLS.Options()
        let state = FetchState(done: done)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            let trusted = SecTrustEvaluateWithError(trust, nil)
            if trusted, let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first {
                state.leaf = SecCertificateCopyData(leaf) as Data
            }
            complete(trusted)
        }, queue)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: tls))
        connection.stateUpdateHandler = { newState in
            switch newState {
            case .ready:
                state.finish(with: state.leaf)
                connection.cancel()
            case .failed, .waiting:
                state.finish(with: nil)
                connection.cancel()
            default:
                break
            }
        }
        queue.asyncAfter(deadline: .now() + timeout) {
            state.finish(with: nil)
            connection.cancel()
        }
        connection.start(queue: queue)
    }

    /// Used only on the fetch's serial queue.
    private final class FetchState: @unchecked Sendable {
        var leaf: Data?
        private var done: (@Sendable (Data?) -> Void)?
        init(done: @escaping @Sendable (Data?) -> Void) { self.done = done }
        func finish(with leaf: Data?) {
            done?(leaf)
            done = nil
        }
    }
}
#endif
