import Foundation
import NeedleTailLogger
import Testing
@testable import PQSRTC

#if !os(Android)

/// A 1:1 call through the conference server: alice sends her camera in section 1 and watches
/// bob's shared screen in section 2 and his camera in section 4.
@Suite(.serialized)
struct RemoteScreenReceiverTests {
    private let id = "#7a1c2e94-0b7f-4f0e-8a55-2f6f0c1d9b10"
    private let constraints = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

    private func peer() throws -> EnginePeerConnection {
        try #require(RTCSession.factory.peerConnection(with: EnginePeerConnectionConfiguration(), constraints: constraints, delegate: nil))
    }

    private func direction(_ direction: EngineMediaDirection, stream: String? = nil) -> EngineMediaTransceiverOptions {
        let start = EngineMediaTransceiverOptions()
        start.direction = direction
        start.streamIds = stream.map { [$0] } ?? []
        return start
    }

    private func negotiate(_ offerer: EnginePeerConnection, _ answerer: EnginePeerConnection) async throws {
        let offer = try await offerer.offer(for: constraints)
        try await offerer.setLocalDescription(offer)
        try await answerer.setRemoteDescription(offer)
        let answer = try await answerer.answer(for: constraints)
        try await answerer.setLocalDescription(answer)
        try await offerer.setRemoteDescription(answer)
    }

    /// Bob starts sharing: the server's offer turns section 2 on. Alice's connection has mapped
    /// his screen to that section's receiver, as it does when the receiver is added.
    @Test func theScreenStaysOnItsOwnSection() async throws {
        func participant(_ name: String) throws -> Call.Participant {
            try Call.Participant(secretName: name, nickname: name, deviceId: "\(name)-device")
        }
        let call = try Call(sharedCommunicationId: id, channelWireId: id, sender: participant("alice"),
                            recipients: [participant("bob")], supportsVideo: true)
        #expect(RTCSession.isTrueOneToOneSfuRoom(call: call))
        let session = await RTCSession(iceServers: [], username: "u", password: "p", delegate: nil)

        let alice = try peer(), server = try peer()
        defer { alice.close(); server.close() }
        let camera = RTCSession.factory.videoTrack(with: RTCSession.factory.videoSource(), trackId: "video_alice_\(id)")
        _ = alice.addTransceiver(of: .audio, init: direction(.sendOnly, stream: "streamId_alice"))
        _ = alice.addTransceiver(with: camera, init: direction(.sendRecv, stream: "streamId_alice"))
        _ = alice.addTransceiver(of: .video, init: direction(.inactive, stream: "screen_alice"))
        try await negotiate(alice, server)

        // Bob joins, and then shares his screen.
        _ = server.addTransceiver(of: .audio, init: direction(.sendOnly, stream: "bob"))
        _ = server.addTransceiver(of: .video, init: direction(.sendOnly, stream: "bob"))
        try await negotiate(server, alice)
        let section = try #require(server.transceivers.first { $0.mid == "2" })
        section.sender.track = RTCSession.factory.videoTrack(with: RTCSession.factory.videoSource(), trackId: "screen_bob_\(id)")
        section.sender.streamIds = ["screen_bob"]
        try section.setDirection(.sendOnly)
        let offer = try await server.offer(for: constraints)
        try await server.setLocalDescription(offer)
        try await alice.setRemoteDescription(offer)

        func track(_ mid: String) throws -> EngineVideoTrack {
            try #require(alice.transceivers.first { $0.mid == mid }?.receiver.track as? EngineVideoTrack)
        }
        let keys = try await KeyManager().generateSenderIdentity(connectionId: id, secretName: "alice")
        let wrapper = EnginePeerConnectionDelegateWrapper(connectionId: id, logger: NeedleTailLogger("[RemoteScreen]"),
                                                       continuation: AsyncStream<PeerConnectionNotifications?>.makeStream().continuation)
        var connection = RTCConnection(id: id, peerConnection: alice, delegateWrapper: wrapper, sender: "alice", recipient: id,
                                       localKeys: keys.localKeys, symmetricKey: keys.symmetricKey, sessionIdentity: keys.sessionIdentity, call: call)
        connection.localVideoTrack = camera
        connection.remoteVideoTracksByParticipantId["bob"] = try track("4")
        connection.remoteScreenTracksByParticipantId["bob"] = try track("2")
        await session.connectionManager.addConnection(connection)

        await session.reconcileAppleRemoteScreenTracksAfterSetRemoteSDP(offer.sdp, connectionId: id)

        let mapped = try #require(await session.connectionManager.findConnection(with: id)?.remoteScreenTracksByParticipantId["bob"])
        let mid = alice.transceivers.first { $0.receiver.track?.trackId == mapped.trackId }?.mid
        #expect(mid == "2", "bob's screen is taken from section \(mid ?? "?")")
        await session.shutdown(with: nil)
    }
}
#endif
