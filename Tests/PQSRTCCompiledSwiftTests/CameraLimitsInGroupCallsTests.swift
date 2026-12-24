import Foundation
import NeedleTailLogger
import Testing
@testable import PQSRTC

#if !os(Android)

/// What the camera may send in a call through the conference server. A group call's
/// connection is named by a plain UUID; only the room it registered tells what it is.
@Suite(.serialized)
struct CameraLimitsInGroupCallsTests {
    private let id = "5b0e3a52-6c1d-4a58-9a3e-0d6a5f0c7e11"

    /// A group call with a camera sender on its connection.
    private func makeGroupCall() async throws -> (session: RTCSession, camera: EngineMediaSender) {
        func participant(_ name: String) throws -> Call.Participant {
            try Call.Participant(secretName: name, nickname: name, deviceId: "\(name)-device")
        }
        let call = try Call(sharedCommunicationId: id, channelWireId: "#\(id)", sender: participant("alice"),
                            recipients: [participant("bob"), participant("carol")], supportsVideo: true)
        let session = await RTCSession(iceServers: [], username: "u", password: "p", delegate: nil)
        try await session.groupCallNegotiation(call: call, sfuRecipientId: "#\(id)")

        let constraints = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let peerConnection = try #require(RTCSession.factory.peerConnection(with: EnginePeerConnectionConfiguration(), constraints: constraints, delegate: nil))
        let track = RTCSession.factory.videoTrack(with: RTCSession.factory.videoSource(), trackId: "video_alice_\(id)")
        let camera = try #require(peerConnection.add(track, streamIds: ["streamId_alice"]))
        let keys = try await KeyManager().generateSenderIdentity(connectionId: id, secretName: "alice")
        let wrapper = EnginePeerConnectionDelegateWrapper(connectionId: id, logger: NeedleTailLogger("[CameraLimits]"),
                                                       continuation: AsyncStream<PeerConnectionNotifications?>.makeStream().continuation)
        var connection = RTCConnection(id: id, peerConnection: peerConnection, delegateWrapper: wrapper, sender: "alice", recipient: "#\(id)",
                                       localKeys: keys.localKeys, symmetricKey: keys.symmetricKey, sessionIdentity: keys.sessionIdentity, call: call)
        connection.localVideoTrack = track
        await session.connectionManager.addConnection(connection)
        return (session, camera)
    }

    /// Video makes room while an offer or answer goes out, and comes back once it has.
    @Test func videoComesBackAfterSignalling() async throws {
        let (session, camera) = try await makeGroupCall()
        func most() -> Int? { camera.parameters.encodings.first?.maxBitrateBps?.intValue }

        await session.noteEssentialOutbound(.begin, connectionId: id)
        await session.noteEssentialOutbound(.begin, connectionId: id)
        #expect(try #require(most()) <= 120_000)
        await session.noteEssentialOutbound(.completed, connectionId: id)
        #expect(try #require(most()) <= 120_000)
        await session.noteEssentialOutbound(.failed, connectionId: id)
        #expect(try #require(most()) >= 1_000_000)
        await session.shutdown(with: nil)
    }

    /// The loop that follows the network runs in a group call, not only in a 1:1 one.
    @Test func theLoopRuns() async throws {
        let (session, camera) = try await makeGroupCall()
        await session.startAdaptiveVideoSendIfNeeded(connectionId: id)
        for _ in 0..<100 where camera.parameters.encodings.first?.maxBitrateBps == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(camera.parameters.encodings.first?.maxBitrateBps != nil)
        await session.shutdown(with: nil)
    }
}
#endif
