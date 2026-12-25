import BinaryCodable
import DoubleRatchetKit
import Foundation
import SwiftRTC
import Testing
#if os(macOS)

@testable import PQSRTC

/// A Direct (peer-to-peer) one-to-one video call in which both people share their screens, the
/// second while the first is still sharing. A call has one share at a time: the second person's
/// start asks the first to stop, as it does in a room.
///
/// Two real sessions in this process. What each hands its transport reaches the other the way
/// the app's CallManager hands it on: start_call → answerCall, call_answered → initiateCall,
/// call_cipher → finishCryptoSessionCreation, and each signalling packet → decrypt →
/// handleOffer / handleAnswer / handleHandshakeCompleted.
///
/// Two things here are not what a call between two phones has:
/// - The network path. No address of one side reaches the other, so ICE never connects and this
///   Mac's microphone and speaker never start. Descriptions, transceivers and directions are
///   negotiated in full; no picture is sent.
/// - The other person's signalling identity. The session does not store it for a call whose id
///   is a UUID with one recipient, which the app's Direct call is. So each test names a `Setup`:
///   either the test stores the identity when the app hands the session the message that
///   carries it, or the call has an id that is not a UUID and the session stores it itself.
@Suite(.serialized)
struct DirectCallBothShareScreenTests {
    /// How the two sessions of a call come to hold each other's signalling identity.
    enum Setup: String, Sendable, CustomTestStringConvertible {
        /// The app's Direct call, whose id is the conversation's UUID. The test stores the identity.
        case appCallIdentityStoredByTest
        /// A call whose id is not a UUID, which the app never makes. The session stores the
        /// identity itself, and the test stores nothing.
        case otherIdIdentityStoredBySession

        var testDescription: String { rawValue }
        var callId: String { self == .otherIdIdentityStoredBySession ? "alice-and-bob" : UUID().uuidString }
        var testStoresIdentity: Bool { self == .appCallIdentityStoredByTest }
        static let negotiating: [Setup] = [.appCallIdentityStoredByTest, .otherIdIdentityStoredBySession]
    }

    enum Sent: Sendable {
        case startCall(Call), callAnswered(Call), cipher(Data, Call), packet(RatchetMessagePacket)
    }

    /// What went over the wire, and what delivering it threw.
    actor Log {
        private(set) var sent = 0, handled = 0
        private(set) var lines: [String] = []
        private(set) var errors: [String] = []
        func noteSent() { sent += 1 }
        func noteHandled(_ line: String, _ error: Error?) {
            handled += 1
            lines.append(error == nil ? line : "\(line) THREW \(error!)")
            if let error { errors.append("\(line): \(error)") }
        }
        var isIdle: Bool { sent == handled }
    }

    /// One app's transport: everything it sends goes to the other app, in order.
    final class Wire: CallTransport {
        let (sent, continuation) = AsyncStream<Sent>.makeStream()
        let log: Log
        init(log: Log) { self.log = log }
        private func send(_ message: Sent) async { await log.noteSent(); continuation.yield(message) }

        func sendStartCall(_ call: Call) async throws { await send(.startCall(call)) }
        func sendCallAnswered(_ call: Call) async throws { await send(.callAnswered(call)) }
        func sendCiphertext(recipient: String, connectionId: String, ciphertext: Data, call: Call) async throws { await send(.cipher(ciphertext, call)) }
        func sendOneToOneMessage(_ packet: RatchetMessagePacket, recipient: Call.Participant) async throws { await send(.packet(packet)) }
        // This user has no other device, and the call uses no server room.
        func sendCallAnsweredAuxDevice(_ call: Call) async throws {}
        func sendSfuMessage(_ packet: RatchetMessagePacket, call: Call) async throws {}
        func negotiateGroupIdentity(call: Call, sfuRecipientId: String) async throws {}
        func requestInitializeGroupCallRecipient(call: Call, sfuRecipientId: String) async throws {}
        func didEnd(call: Call, endState: CallStateMachine.EndState) async throws {}
    }

    /// What the call screen is told, as VideoCallViewController reads it from the session.
    actor Screen {
        private(set) var saysSharing = false
        private(set) var shownScreens: Set<String> = []
        func localShare(_ isSharing: Bool) { saysSharing = isSharing }
        func remoteScreen(_ event: RemoteScreenTrackEvent) {
            if event.isActive { shownScreens.insert(event.participantId) } else { shownScreens.remove(event.participantId) }
        }
    }

    struct Person: Sendable {
        let me: Call.Participant
        let session: RTCSession
        let wire: Wire
        let screen: Screen
        var name: String { me.secretName }
    }

    /// The description a signalling packet carries, without its sender's addresses.
    static func description(in call: Call) throws -> PQSRTC.SessionDescription {
        let carried = try BinaryDecoder().decode(PQSRTC.SessionDescription.self, from: try #require(call.metadata))
        let lines = carried.sdp.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("a=candidate:") && $0 != "a=end-of-candidates" }
        return try PQSRTC.SessionDescription(fromRTC: EngineSessionDescription(type: carried.type.rtcSdpType, sdp: lines.joined(separator: "\r\n") + "\r\n"))
    }

    /// Stands in for the lines of `createCryptoPeerConnection` and `finishCryptoSessionCreation`
    /// that store the other person's signalling identity, which a call with a UUID id skips.
    static func storeSignallingIdentity(carriedBy call: Call, in session: RTCSession) async throws {
        let id = call.sharedCommunicationId
        guard let props = call.signalingIdentityProps, await (try? session.pcKeyManager.fetchConnectionIdentity(connection: id)) == nil else { return }
        _ = try await session.pcKeyManager.createRecipientIdentity(connectionId: id, props: props)
    }

    /// What `to`'s app does with a message from `from` (CallManager).
    static func deliver(_ message: Sent, from: Person, to: Person, started: Call, storingSignallingIdentity: Bool) async throws -> String {
        switch message {
        case .startCall(var call):
            // The callee answers on this device (CallManager.answerCall).
            var recipient = try #require(call.recipients.first)
            recipient.deviceId = to.me.deviceId
            call.recipients = [recipient]
            try await to.session.answerCall(call)
            return "start_call"
        case .callAnswered(let answered):
            // The callee's identities onto the call the caller tracks (CallManager.finishStartCall).
            var call = started
            call.frameIdentityProps = answered.frameIdentityProps
            call.signalingIdentityProps = answered.signalingIdentityProps
            if storingSignallingIdentity { try await storeSignallingIdentity(carriedBy: call, in: to.session) }
            try await to.session.initiateCall(with: call)
            return "call_answered"
        case .cipher(let ciphertext, var call):
            call.sender.deviceId = from.me.deviceId
            if storingSignallingIdentity { try await storeSignallingIdentity(carriedBy: call, in: to.session) }
            _ = try await to.session.finishCryptoSessionCreation(ciphertext: ciphertext, call: call)
            return "call_cipher"
        case .packet(let packet):
            let plaintext = try await to.session.decryptOneToOneSignaling(
                header: packet.ratchetMessage.header, ciphertext: packet.ratchetMessage, connectionId: packet.sfuIdentity.normalizedConnectionId)
            let call = try BinaryDecoder().decode(Call.self, from: plaintext)
            switch packet.flag {
            case .offer:
                _ = try await to.session.handleOffer(call: call, sdp: try description(in: call), answerDeviceId: to.me.deviceId)
            case .answer:
                try await to.session.handleAnswer(call: call, sdp: try description(in: call))
            case .handshakeComplete:
                try await to.session.handleHandshakeCompleted(call)
            case .screenSharePreempt:
                await to.session.handleInboundScreenSharePreempt(call: call, sfuIdentity: packet.sfuIdentity)
            case .candidate:
                break // An address: not delivered, see the note on the suite.
            case .participants, .participantDemuxId, .mediaReady:
                break // As in the app.
            }
            return "\(packet.flag)"
        }
    }

    /// A Direct video call from Alice to Bob.
    final class DirectCall: Sendable {
        let alice: Person, bob: Person
        let id: String
        let log: Log
        private let started: Call
        private let tasks: [Task<Void, Never>]

        init(_ setup: Setup) async throws {
            let log = Log()
            func person(_ name: String) async throws -> Person {
                let wire = Wire(log: log)
                let me = try Call.Participant(secretName: name, nickname: name.capitalized, deviceId: UUID().uuidString)
                // `.all`: no retry over a relay, which is only for a call whose ICE has not connected.
                let session = await RTCSession(iceServers: [], username: "u", password: "p", iceTransportPolicyStrategy: .all, delegate: wire)
                await session.setSessionParticipant(me)
                return Person(me: me, session: session, wire: wire, screen: Screen())
            }
            let alice = try await person("alice"), bob = try await person("bob")
            // The app's Direct call has the conversation's UUID and no channel (SplitView.startDirectCall).
            let started = try Call(sharedCommunicationId: setup.callId, sender: alice.me, recipients: [bob.me], supportsVideo: true)

            var tasks: [Task<Void, Never>] = []
            for (from, to) in [(alice, bob), (bob, alice)] {
                tasks.append(Task {
                    for await message in from.wire.sent {
                        var kind = "\(message)".prefix { $0 != "(" }.description, failure: Error?
                        do {
                            kind = try await DirectCallBothShareScreenTests.deliver(
                                message, from: from, to: to, started: started, storingSignallingIdentity: setup.testStoresIdentity)
                        } catch { failure = error }
                        await log.noteHandled("\(from.name)→\(to.name) \(kind)", failure)
                    }
                })
                let localShare = await to.session.localScreenShareStateStream()
                tasks.append(Task { for await isSharing in localShare { await to.screen.localShare(isSharing) } })
                let remoteScreens = await to.session.remoteScreenTrackStream()
                tasks.append(Task { for await event in remoteScreens { await to.screen.remoteScreen(event) } })
            }
            (self.alice, self.bob, id, self.log, self.started, self.tasks) = (alice, bob, started.sharedCommunicationId, log, started, tasks)
        }

        /// Alice presses the video call button (CallManager.startCall for a one-to-one call).
        func start() async throws {
            try await alice.session.setupCallState(started)
            try await alice.session.startCall(started)
        }

        private func connection(_ person: Person) async -> RTCConnection? {
            await person.session.connectionManager.findConnection(with: id)
        }

        /// Whether nothing is on its way any more and both connections hold an answered description.
        func comesToRest(within limit: Duration = .seconds(20)) async -> Bool {
            let end = ContinuousClock.now + limit
            var quiet = 0
            while quiet < 15, ContinuousClock.now < end {
                var isQuiet = await log.isIdle
                for person in [alice, bob] {
                    let peer = await connection(person)?.peerConnection
                    let renegotiating = await person.session.screenShareRenegotiationInProgress
                    isQuiet = isQuiet && peer?.signalingState == .stable && peer?.remoteDescription != nil && !renegotiating
                }
                quiet = isQuiet ? quiet + 1 : 0
                try? await Task.sleep(for: .milliseconds(20))
            }
            return quiet >= 15
        }

        func settle(_ what: Comment) async throws {
            let atRest = await comesToRest()
            let errors = await log.errors, lines = await log.lines
            try #require(errors.isEmpty, "\(what): delivering a message threw: \(errors)")
            try #require(atRest, "\(what): the exchange did not come to rest. Delivered: \(lines)")
        }

        /// The person presses Share and picks a display; the description that follows is answered.
        func share(_ person: Person) async throws {
            try await person.session.addScreenTrackToStream(target: .entireScreen(displayID: 1), connectionId: id)
            try await settle("\(person.name)'s share is negotiated")
        }

        /// The person presses Stop Share; the description that follows is answered.
        func stopSharing(_ person: Person) async throws {
            await person.session.removeScreenTrackFromStream(connectionId: id)
            try await settle("\(person.name)'s share is taken away")
        }

        private func negotiated(_ transceiver: EngineMediaTransceiver) async -> MediaDirection? {
            await transceiver.state.withLock { $0.engine }?.currentDirection
        }

        /// Whether `sharer`'s screen reaches `viewer`: the viewer holds the sharer's screen track,
        /// and the section that carries it was negotiated to send on the sharer's side and to
        /// receive on the viewer's.
        func screenReaches(from sharer: Person, to viewer: Person) async -> Bool {
            guard let sending = await connection(sharer), let receiving = await connection(viewer),
                  let screen = sending.localScreenTrack,
                  let sender = sending.peerConnection.transceivers.first(where: { $0.sender.track === screen }),
                  let receiver = receiving.peerConnection.transceivers.first(where: { $0.mid == sender.mid }),
                  receiving.remoteScreenTracksByParticipantId.keys.contains(where: { RTCSession.remoteScreenShareParticipantMatches($0, sharer.name) })
            else { return false }
            let sends = await negotiated(sender)?.sends == true, receives = await negotiated(receiver)?.receives == true
            return sends && receives
        }

        /// Both sides as they are, for a failure's message.
        func picture() async -> String {
            var sides: [String] = []
            for person in [alice, bob] {
                guard let connection = await connection(person) else { sides.append("\(person.name): no connection"); continue }
                var sections: [String] = []
                for transceiver in connection.peerConnection.transceivers where transceiver.mediaType == .video {
                    let settled = await negotiated(transceiver)?.rawValue ?? "none"
                    sections.append("mid \(transceiver.mid) wants \(transceiver.direction) negotiated \(settled) sends \(transceiver.sender.track?.trackId ?? "-") receives \(transceiver.receiver.track?.trackId ?? "-")")
                }
                let described = EngineSdpSection.sections(of: connection.peerConnection.localDescription?.sdp ?? "").filter(\.isVideo).map { "\($0.mid):\($0.direction)" }
                sides.append("""
                \(person.name.uppercased()): app says sharing=\(await person.screen.saysSharing), shows screens of \(await person.screen.shownScreens.sorted()), \
                holds local screen track=\(connection.localScreenTrack != nil), remote screen tracks of \(connection.remoteScreenTracksByParticipantId.keys.sorted()), \
                own description's video sections \(described), transceivers [\(sections.joined(separator: " | "))]
                """)
            }
            return sides.joined(separator: " ;; ")
        }

        func end() async {
            for person in [alice, bob] {
                person.wire.continuation.finish()
                await person.session.shutdown(with: nil)
            }
            for task in tasks { task.cancel() }
        }
    }

    /// Runs `body` on a Direct call, with ScreenCaptureKit stood in for, and ends the call after it.
    static func onDirectCall(_ setup: Setup, _ body: (DirectCall) async throws -> Void) async throws {
        MacScreenCaptureSource.startCaptureForTesting = {}
        let call = try await DirectCall(setup)
        let result: Result<Void, Error>
        do { result = .success(try await body(call)) } catch { result = .failure(error) }
        await call.end()
        MacScreenCaptureSource.startCaptureForTesting = nil
        try result.get()
    }

    @Test("when the second person starts sharing while the first still shares, the first share ends and the second is seen", arguments: Setup.negotiating)
    func secondShareWhileTheFirstStillShares(setup: Setup) async throws {
        try await Self.onDirectCall(setup) { call in
            let (alice, bob) = (call.alice, call.bob)
            try await call.start()
            try await call.settle("the call's first offer is answered")

            try await call.share(alice)
            let before = await call.picture()
            try #require(await call.screenReaches(from: alice, to: bob), "set-up: Bob sees Alice's screen before he starts his own. \(before)")

            try await call.share(bob)

            let state = await call.picture()
            #expect(await call.screenReaches(from: bob, to: alice), "Bob's screen does not reach Alice. \(state)")
            #expect(await bob.screen.saysSharing, "\(state)")
            #expect(await alice.screen.saysSharing == false, "Alice's app still says she is sharing. \(state)")
            #expect(await alice.session._macScreenCaptureSourceStorage == nil, "Alice's capture still runs. \(state)")
        }
    }

    @Test("control: one person shares and the other sees it", arguments: ["alice", "bob"], Setup.negotiating)
    func oneShare(sharer: String, setup: Setup) async throws {
        try await Self.onDirectCall(setup) { call in
            let (from, to) = sharer == "alice" ? (call.alice, call.bob) : (call.bob, call.alice)
            try await call.start()
            try await call.settle("the call's first offer is answered")

            try await call.share(from)

            let state = await call.picture()
            #expect(await call.screenReaches(from: from, to: to), "\(state)")
            #expect(await from.screen.saysSharing, "\(state)")
            #expect(await to.screen.saysSharing == false, "\(state)")
            #expect(await to.screen.shownScreens.contains { RTCSession.remoteScreenShareParticipantMatches($0, from.name) }, "\(state)")
        }
    }

    @Test("control: the first person stops sharing, then the second shares, and the first sees it", arguments: Setup.negotiating)
    func secondShareAfterTheFirstStopped(setup: Setup) async throws {
        try await Self.onDirectCall(setup) { call in
            let (alice, bob) = (call.alice, call.bob)
            try await call.start()
            try await call.settle("the call's first offer is answered")
            try await call.share(alice)
            let before = await call.picture()
            try #require(await call.screenReaches(from: alice, to: bob), "set-up: Bob sees Alice's screen. \(before)")

            try await call.stopSharing(alice)
            try await call.share(bob)

            let state = await call.picture()
            #expect(await call.screenReaches(from: bob, to: alice), "\(state)")
            #expect(await bob.screen.saysSharing, "\(state)")
            #expect(await alice.screen.saysSharing == false, "\(state)")
        }
    }
}
#endif
