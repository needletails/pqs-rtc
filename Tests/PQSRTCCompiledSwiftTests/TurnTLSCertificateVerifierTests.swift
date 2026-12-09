//
//  TurnTLSCertificateVerifierTests.swift
//  pqs-rtc
//
//  The TURN TLS verifier accepts only the certificate the system validated for a turns: server.
//

#if canImport(WebRTC) && os(macOS)
import Foundation
import Testing
import WebRTC
@testable import PQSRTC

@Suite("TURN TLS certificate verifier")
struct TurnTLSCertificateVerifierTests {
    private let leaf = Data([0x30, 0x82, 0x01, 0x0A, 0x01])
    private let other = Data([0x30, 0x82, 0x01, 0x0A, 0x02])

    @Test("turns: URLs give their host and port; other URLs are ignored")
    func parsesTurnsEndpoints() {
        let endpoints = TurnTLSCertificateVerifier.turnsEndpoints(in: [
            "stun:turn.example.com:5344",
            "turn:turn.example.com:5344",
            "turns:turn.example.com:5344?transport=tcp",
            "turns:turn.example.com:5344?transport=tcp",
            "TURNS:other.example.com",
            "turns:[2001:db8::1]:443",
            "turns:bad.example.com:notaport",
        ])
        #expect(endpoints.map(\.host) == ["turn.example.com", "other.example.com", "2001:db8::1"])
        #expect(endpoints.map(\.port) == [5344, 5349, 443])
    }

    @Test("The certificate the system validated is accepted; any other is refused")
    func acceptsOnlyTheValidatedLeaf() {
        let leaf = leaf
        let verifier = TurnTLSCertificateVerifier(iceServerURLs: ["turns:turn.example.com:5344"]) { host, port, done in
            #expect(host == "turn.example.com" && port == 5344)
            done(leaf)
        }
        #expect(verifier.verify(leaf))
        #expect(!verifier.verify(other))
    }

    @Test("WebRTC's handshake waits for a validation that is still running")
    func waitsForARunningValidation() {
        let leaf = leaf
        let verifier = TurnTLSCertificateVerifier(iceServerURLs: ["turns:turn.example.com:5344"]) { _, _, done in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done(leaf) }
        }
        #expect(verifier.verify(leaf))
    }

    @Test("Nothing is accepted when the system refuses the server, or there is no turns: server")
    func refusesWhenValidationFails() {
        let failed = TurnTLSCertificateVerifier(iceServerURLs: ["turns:turn.example.com:5344"]) { _, _, done in done(nil) }
        #expect(!failed.verify(leaf))
        let none = TurnTLSCertificateVerifier(iceServerURLs: ["stun:turn.example.com:5344"]) { _, _, _ in
            Issue.record("no connection should be made without a turns: server")
        }
        #expect(!none.verify(leaf))
    }

    @Test("A peer connection can be created with the verifier")
    func peerConnectionAcceptsVerifier() throws {
        let factory = RTCPeerConnectionFactory()
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        let connection = factory.peerConnection(
            with: configuration,
            constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
            certificateVerifier: TurnTLSCertificateVerifier(iceServerURLs: []),
            delegate: nil)
        #expect(connection != nil)
        connection?.close()
    }

    /// Real servers, so it runs only with PQSRTC_RUN_NETWORK_TESTS=1.
    @Test("The real fetch returns a Let's Encrypt server's certificate and refuses bad ones",
          .enabled(if: ProcessInfo.processInfo.environment["PQSRTC_RUN_NETWORK_TESTS"] == "1"))
    func realFetch() async {
        func fetch(_ host: String) async -> Data? {
            await withCheckedContinuation { continuation in
                TurnTLSCertificateVerifier.fetchValidatedLeaf(host, 443) { continuation.resume(returning: $0) }
            }
        }
        let good = await fetch("letsencrypt.org")
        #expect((good?.count ?? 0) > 500)
        #expect(await fetch("self-signed.badssl.com") == nil)
        #expect(await fetch("wrong.host.badssl.com") == nil)
        #expect(await fetch("expired.badssl.com") == nil)
    }
}
#endif
