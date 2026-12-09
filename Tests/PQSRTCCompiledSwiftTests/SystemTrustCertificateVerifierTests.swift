//
//  SystemTrustCertificateVerifierTests.swift
//  pqs-rtc
//
//  The TURN TLS verifier accepts a certificate only if the system trusts it.
//

#if canImport(WebRTC) && os(macOS)
import Foundation
import Security
import Testing
import WebRTC
@testable import PQSRTC

@Suite("TURN TLS system-trust verifier")
struct SystemTrustCertificateVerifierTests {
    /// A root the system trusts, as DER.
    private func systemRoot() throws -> Data {
        var anchors: CFArray?
        #expect(SecTrustCopyAnchorCertificates(&anchors) == errSecSuccess)
        let certificates = try #require(anchors as? [SecCertificate])
        return try #require(certificates.first).derData
    }

    @Test("A certificate that chains to a system root is accepted")
    func systemRootIsAccepted() throws {
        #expect(SystemTrustCertificateVerifier().verify(try systemRoot()))
    }

    @Test("The same certificate with its signature altered is refused")
    func alteredCertificateIsRefused() throws {
        var der = try systemRoot()
        der[der.count - 8] ^= 0xFF  // inside the signature value at the end of the DER
        #expect(!SystemTrustCertificateVerifier().verify(der))
    }

    @Test("Bytes that are not a certificate are refused")
    func garbageIsRefused() {
        #expect(!SystemTrustCertificateVerifier().verify(Data([0x30, 0x03, 0x02, 0x01, 0x00])))
    }

    @Test("A peer connection can be created with the verifier")
    func peerConnectionAcceptsVerifier() throws {
        let factory = RTCPeerConnectionFactory()
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.iceServers = [RTCIceServer(urlStrings: ["turns:turn.example.test:5344?transport=tcp"],
                                                 username: "u", credential: "p")]
        let connection = factory.peerConnection(
            with: configuration,
            constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
            certificateVerifier: SystemTrustCertificateVerifier(),
            delegate: nil)
        #expect(connection != nil)
        connection?.close()
    }
}

private extension SecCertificate {
    var derData: Data { SecCertificateCopyData(self) as Data }
}
#endif
