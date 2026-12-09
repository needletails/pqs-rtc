import Foundation
import Testing

/// Android builds its PeerConnection in Kotlin (SKIP INSERT), which does not compile on macOS,
/// so this is a source contract: the connection gets a certificate verifier that accepts only
/// certificates chaining to Android's trusted roots, so `turns:` works with Let's Encrypt.
@Suite("Android TURN TLS system trust")
struct AndroidTurnsSystemTrustTests {
    @Test
    func peerConnectionUsesSystemTrustVerifier() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/PQSRTC/Android/AndroidRTCClient.swift"),
            encoding: .utf8
        )
        let body = try SourceContract.sourceBody(of: "createPeerConnection(", in: source)
        let store = try #require(body.range(of: "KeyStore.getInstance(\"AndroidCAStore\")"))
        let validate = try #require(body.range(of: "CertPathValidator.getInstance(\"PKIX\").validate(path, params)"))
        let refuse = try #require(body.range(of: "false"))
        let wired = try #require(body.range(of: ".setSSLCertificateVerifier(verifier)"))
        let created = try #require(body.range(of: "factory.createPeerConnection(config, dependencies)"))
        #expect(store.upperBound < validate.lowerBound)
        #expect(validate.upperBound < wired.lowerBound)
        #expect(wired.upperBound < created.lowerBound)
        #expect(body.contains("cert.checkValidity()"))
        #expect(!body.contains("factory.createPeerConnection(config, obs)"))
        _ = refuse
    }
}
