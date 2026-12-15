import Foundation
import DoubleRatchetKit
import Logging
import Synchronization
import Testing

@testable import PQSRTC

/// The peer can answer a 1:1 call through the SFU before the SFU's registration reply arrives.
/// The media start then finds no identity for the room, and the reply has to start it.
@Suite(.serialized)
struct AnswerBeforeRegistrationTests {
    actor Transport: RTCTransportEvents {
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

    private let room = "#\(UUID().uuidString.lowercased())"

    /// A session in the room, and the SFU's registration reply for it, not yet delivered.
    private func joined(_ room: String) async throws -> (RTCSession, Transport, Call) {
        let transport = Transport()
        let session = await RTCSession(iceServers: [], username: "u", password: "p", delegate: transport)
        let alice = try Call.Participant(secretName: "alice", nickname: "Alice", deviceId: UUID().uuidString)
        let bob = try Call.Participant(secretName: "bob", nickname: "Bob", deviceId: UUID().uuidString)
        try await session.join(sender: alice, participants: [bob], sfuRecipientId: room, supportsVideo: false)
        let end = ContinuousClock.now + .seconds(5)
        while await transport.negotiated.isEmpty, .now < end { try await Task.sleep(for: .milliseconds(20)) }
        var reply = try #require(await transport.negotiated.last)
        let identity = try await KeyManager().generateSenderIdentity(connectionId: room, secretName: room)
        reply.signalingIdentityProps = try #require(await identity.sessionIdentity.props(symmetricKey: identity.symmetricKey))
        return (session, transport, reply)
    }

    @Test("a registration reply that comes after the answer starts the media, once")
    func answerFirst() async throws {
        let (session, transport, reply) = try await joined(room)
        try await session.beginGroupCallMediaAfterSfuRegistrationIfNeeded(sfuRecipientId: room)
        #expect(await !session.hasConnection(id: reply.sharedCommunicationId))

        try await session.createSFUIdentity(sfuRecipientId: room, call: reply)
        #expect(await session.hasConnection(id: reply.sharedCommunicationId))
        try await session.createSFUIdentity(sfuRecipientId: room, call: reply)
        #expect(await transport.offers == 1)
        await session.shutdown(with: nil)
    }

    @Test("a registration reply that comes after the call ended starts nothing", arguments: [false, true])
    func endedFirst(isUppercase: Bool) async throws {
        let room = isUppercase ? room.uppercased() : room
        let (session, transport, reply) = try await joined(room)
        try await session.beginGroupCallMediaAfterSfuRegistrationIfNeeded(sfuRecipientId: room)
        #expect(await session.sfuMediaStartsAwaitingRegistration.count == 1)
        await session.shutdown(with: reply)
        #expect(await session.sfuMediaStartsAwaitingRegistration.isEmpty)

        try await session.createSFUIdentity(sfuRecipientId: room, call: reply)
        #expect(await !session.hasConnection(id: reply.sharedCommunicationId))
        #expect(await transport.offers == 0)
        await session.shutdown(with: nil)
    }

    @Test("a registration reply alone starts nothing: a 1:1 call waits for its answer")
    func registrationFirst() async throws {
        let (session, transport, reply) = try await joined(room)
        try await session.createSFUIdentity(sfuRecipientId: room, call: reply)
        #expect(await !session.hasConnection(id: reply.sharedCommunicationId))
        #expect(await transport.offers == 0)
        await session.shutdown(with: nil)
    }
}

@Suite
struct NeedleTailLogHandlerTests {
    @Test("SwiftRTC's lines read as one sentence with its details behind it")
    func line() {
        let lines = Mutex<[String]>([])
        var logger = Logger(label: "[SwiftRTC]", factory: { _ in
            NeedleTailLogHandler { level, line in lines.withLock { $0.append("\(level) \(line)") } }
        })
        logger[metadataKey: "swiftrtc.component"] = "ice"
        logger[metadataKey: "swiftrtc.connection"] = "470fad88"
        logger.info("state changed", metadata: ["state": "connected"])
        logger.debug("not at this level")
        #expect(lines.withLock { $0 } == ["info [ice] state changed connection=470fad88 state=connected"])
    }
}
