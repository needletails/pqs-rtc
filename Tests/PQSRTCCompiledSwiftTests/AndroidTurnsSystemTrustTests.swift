import Foundation
import Testing

/// Android builds its PeerConnection in Kotlin (SKIP INSERT), which does not compile on macOS,
/// so this is a source contract: the connection gets a certificate verifier that accepts only
/// the certificate Android itself validated (system roots and host name) for a `turns:` server.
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
        let systemHandshake = try #require(body.range(of: "SSLSocketFactory.getDefault().createSocket()"))
        let handshake = try #require(body.range(of: "socket.startHandshake()"))
        let hostName = try #require(body.range(of: "getDefaultHostnameVerifier().verify(endpoint.first, socket.session)"))
        let record = try #require(body.range(of: "validatedLeaves.add("))
        let exactMatch = try #require(body.range(of: "validatedLeaves.contains(android.util.Base64.encodeToString(der"))
        let wired = try #require(body.range(of: ".setSSLCertificateVerifier(verifier)"))
        let created = try #require(body.range(of: "factory.createPeerConnection(config, dependencies)"))
        #expect(systemHandshake.upperBound < handshake.lowerBound)
        #expect(handshake.upperBound < hostName.lowerBound)
        #expect(hostName.upperBound < record.lowerBound)
        #expect(record.upperBound < exactMatch.lowerBound)
        #expect(exactMatch.upperBound < wired.lowerBound)
        #expect(wired.upperBound < created.lowerBound)
        #expect(!body.contains("factory.createPeerConnection(config, obs)"))
    }
}
