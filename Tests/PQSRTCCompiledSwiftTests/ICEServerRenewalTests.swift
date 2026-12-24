import Foundation
import Testing
@testable import PQSRTC

#if !os(Android)
/// TURN log-ins expire, and a session can outlive the one it was made with.
struct ICEServerRenewalTests {
    @Test("Connections made after the servers change use the new ones, and earlier ones keep theirs")
    func newConnectionsUseTheNewLogin() async throws {
        let session = await RTCSession(iceServers: ["stun:127.0.0.1:1"], username: "old", password: "old password", delegate: RelayFallbackRetryTests.Transport())
        let before = try await makeConnection(in: session)

        await session.setICEServers(["turns:127.0.0.1:2?transport=tcp"], username: "new", password: "new password")
        let after = try await makeConnection(in: session)

        #expect(after.iceServers.map(\.urlStrings) == [["turns:127.0.0.1:2?transport=tcp"]])
        #expect(after.iceServers.map(\.username) == ["new"])
        #expect(after.iceServers.map(\.credential) == ["new password"])
        #expect(before.iceServers.map(\.username) == ["old"])
        await session.destroySession()
    }

    @Test("A connection to the conference server asks no STUN server; a Direct call's does")
    func serverConnectionsAskNoSTUNServer() async throws {
        let servers = ["stun:127.0.0.1:1", "turns:127.0.0.1:2?transport=tcp"]
        let session = await RTCSession(iceServers: servers, username: "user", password: "password", delegate: RelayFallbackRetryTests.Transport())
        let direct = try await makeConnection(in: session)
        #expect(direct.iceServers.map(\.urlStrings) == [servers])
        await session.destroySession()

        let serverSession = await RTCSession(iceServers: servers, username: "user", password: "password", delegate: RelayFallbackRetryTests.Transport())
        let throughServer = try await makeConnection(in: serverSession, throughServer: true)
        #expect(throughServer.iceServers.map(\.urlStrings) == [["turns:127.0.0.1:2?transport=tcp"]])
        await serverSession.destroySession()
    }

    @Test("A Direct call asks a STUN server known by name over DTLS, on the port it was named with")
    func directCallsAskByNameOverDTLS() {
        let servers = ["stun:turn.example.test:5344", "STUN:turn.example.test", "turns:turn.example.test:5344?transport=tcp",
                       "stun:192.0.2.1:3478", "stun:[2001:db8::1]:3478", "stuns:turn.example.test:5344", "turn:turn.example.test:5344"]
        #expect(RTCSession.iceServerURLs(servers, connectingToServer: false) == [
            "stuns:turn.example.test:5344", "stuns:turn.example.test:3478", "turns:turn.example.test:5344?transport=tcp",
            // An address has no name for a certificate to prove.
            "stun:192.0.2.1:3478", "stun:[2001:db8::1]:3478",
            "stuns:turn.example.test:5344", "turn:turn.example.test:5344",
        ])
        #expect(RTCSession.iceServerURLs(servers, connectingToServer: true) == [
            "turns:turn.example.test:5344?transport=tcp", "turn:turn.example.test:5344",
        ])
    }

    /// `throughServer`: the call's room on the conference server, `#<call id>`, is registered
    /// first, as the app does for group calls and 1:1 calls through the server.
    private func makeConnection(in session: RTCSession, throughServer: Bool = false) async throws -> EnginePeerConnectionConfiguration {
        let alice = try Call.Participant(secretName: "alice", nickname: "Alice", deviceId: UUID().uuidString)
        let bob = try Call.Participant(secretName: "bob", nickname: "Bob", deviceId: UUID().uuidString)
        let call = try Call(sharedCommunicationId: UUID().uuidString, sender: alice, recipients: [bob], supportsVideo: false, isActive: true)
        if throughServer { try await session.groupCallNegotiation(call: call, sfuRecipientId: "#\(call.sharedCommunicationId)") }
        let id = call.sharedCommunicationId
        let identity = try await session.keyManager.generateSenderIdentity(connectionId: id, secretName: alice.secretName)
        _ = try await session.pcKeyManager.generateSenderIdentity(connectionId: id, secretName: alice.secretName)
        for keys in await [session.keyManager, session.pcKeyManager] {
            let remote = try await KeyManager().generateSenderIdentity(connectionId: id, secretName: bob.secretName)
            let props = try #require(await remote.sessionIdentity.props(symmetricKey: remote.symmetricKey))
            _ = try await keys.createRecipientIdentity(connectionId: id, props: props)
        }
        try await session.createStateStream(with: call)
        _ = try await session.createPeerConnection(with: call, sender: alice.secretName, recipient: bob.secretName, localIdentity: identity)
        return try #require(await session.connectionManager.findConnection(with: id)).peerConnection.configuration
    }
}
#endif
