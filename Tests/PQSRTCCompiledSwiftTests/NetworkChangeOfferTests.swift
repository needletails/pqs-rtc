import DoubleRatchetKit
import Foundation
import SwiftRTC
import Testing
@testable import PQSRTC

#if !os(Android)
/// The signalling connection drops with the network it was on, so the offer that moves a call to
/// the next network can be lost on the way.
@Suite(.serialized)
struct NetworkChangeOfferTests {
    private actor Transport: RTCTransportEvents {
        private(set) var negotiated: [Call] = []
        private(set) var offers = 0

        func sendSfuMessage(_ packet: RatchetMessagePacket, call: Call) async throws {
            if packet.flag == .offer { offers += 1 }
        }
        func negotiateGroupIdentity(call: Call, sfuRecipientId: String) async throws { negotiated.append(call) }
        func sendCiphertext(recipient: String, connectionId: String, ciphertext: Data, call: Call) async throws {}
        func sendStartCall(_ call: Call) async throws {}
        func sendCallAnswered(_ call: Call) async throws {}
        func sendCallAnsweredAuxDevice(_ call: Call) async throws {}
        func sendOneToOneMessage(_ packet: RatchetMessagePacket, recipient: Call.Participant) async throws {}
        func didEnd(call: Call, endState: CallStateMachine.EndState) async throws {}
        func requestInitializeGroupCallRecipient(call: Call, sfuRecipientId: String) async throws {}
    }

    private func reaches(_ count: Int, of transport: Transport, within seconds: Double) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while .now < end {
            if await transport.offers >= count { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await transport.offers >= count
    }

    @Test("the offer for a new network goes out again until it is answered, and then no more")
    func repeatsUntilAnswered() async throws {
        let transport = Transport()
        let session = await RTCSession(iceServers: [], username: "u", password: "p", delegate: transport)
        let room = "sfu"
        let alice = try Call.Participant(secretName: "alice", nickname: "Alice", deviceId: UUID().uuidString)
        let bob = try Call.Participant(secretName: "bob", nickname: "Bob", deviceId: UUID().uuidString)
        try await session.join(sender: alice, participants: [bob], sfuRecipientId: room, supportsVideo: false)
        while await transport.negotiated.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        var call = try #require(await transport.negotiated.last)
        let identity = try await KeyManager().generateSenderIdentity(connectionId: room, secretName: room)
        call.signalingIdentityProps = try #require(await identity.sessionIdentity.props(symmetricKey: identity.symmetricKey))
        try await session.createSFUIdentity(sfuRecipientId: room, call: call)
        _ = try await session.beginGroupCallMediaAfterSfuRegistrationIfNeeded(sfuRecipientId: room, updatedCall: call)
        #expect(await reaches(1, of: transport, within: 5))

        // The SFU answers the first offer.
        let sfu = try PeerConnection(configuration: .init())
        let connection = try #require(await session.connectionManager.findConnection(with: call.sharedCommunicationId)).peerConnection
        func answer() async throws {
            try await sfu.setRemoteDescription(.init(type: .offer, sdp: try #require(connection.localDescription?.sdp)))
            try await connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: try await sfu.setLocalDescription().sdp))
        }
        try await answer()
        await session.callState.transition(to: .connecting(.outbound(.voice), call))
        await session.callState.transition(to: .connected(.outbound(.voice), call))

        let moving = Task { await session.offerOnNewNetwork(connectionId: call.sharedCommunicationId) }
        #expect(await reaches(2, of: transport, within: 4))
        #expect(await reaches(3, of: transport, within: 8))
        try await answer()
        #expect(await !reaches(4, of: transport, within: 8))
        await moving.value

        await sfu.close()
        await session.shutdown(with: nil)
    }
}
#endif
