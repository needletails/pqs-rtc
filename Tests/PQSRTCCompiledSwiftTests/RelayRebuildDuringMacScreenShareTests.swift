import Foundation
import Testing
import DoubleRatchetKit
#if os(macOS)

@testable import PQSRTC

extension RTCSession {
    /// Whether the relay fallback timer of `connectionId` is armed (read only).
    fileprivate func relayFallbackTimerIsArmed(connectionId: String) -> Bool {
        connectionFallbackStateByConnectionId[normalizedFallbackConnectionId(for: connectionId)]?.timeoutTask != nil
    }
}

/// A caller shares their screen, the media path is lost and the session rebuilds the peer
/// connection through the relay. The rebuild tells the app "not sharing", so it must also stop
/// the screen capture: the app's share button now opens the picker and can no longer stop it.
///
/// What stands in for what:
/// - ScreenCaptureKit: `MacScreenCaptureSource.startCaptureForTesting` (no real capture starts).
/// - The other device (Bob): a second peer connection that answers every offer; its answers
///   reach the session through `handleAnswer`, as the app delivers them.
/// - The network: ICE candidates are left out of the descriptions both ways, so the two peer
///   connections never really connect (a real connection would start the audio device). The
///   engine's ICE reports are yielded on the peer-notifications stream instead, the same two
///   notifications `EnginePeerConnection` emits, in the same order.
@Suite(.serialized)
struct RelayRebuildDuringMacScreenShareTests {
    actor Transport: CallTransport {
        /// The flags of the signalling packets the session handed over for sending.
        private(set) var sentFlags: [PacketFlag] = []

        func sendCiphertext(recipient: String, connectionId: String, ciphertext: Data, call: Call) async throws {}
        func sendSfuMessage(_ packet: RatchetMessagePacket, call: Call) async throws {
            sentFlags.append(packet.flag)
        }
        func sendStartCall(_ call: Call) async throws {}
        func sendCallAnswered(_ call: Call) async throws {}
        func sendCallAnsweredAuxDevice(_ call: Call) async throws {}
        func sendOneToOneMessage(_ packet: RatchetMessagePacket, recipient: Call.Participant) async throws {
            sentFlags.append(packet.flag)
        }
        func negotiateGroupIdentity(call: Call, sfuRecipientId: String) async throws {}
        func requestInitializeGroupCallRecipient(call: Call, sfuRecipientId: String) async throws {}
        func didEnd(call: Call, endState: CallStateMachine.EndState) async throws {}

        func offerCount() -> Int { sentFlags.filter { $0 == .offer }.count }
    }

    /// What `localScreenShareStateStream()` told the app, in order.
    actor Recorder {
        private(set) var values: [Bool] = []
        func append(_ value: Bool) { values.append(value) }
    }

    struct SharingCall {
        let session: RTCSession
        let transport: Transport
        let call: Call
        let connectionId: String
        let states: Recorder
        let stateTask: Task<Void, Never>
        /// The capture source the share started, to tell it from a later one.
        let shareCaptureSource: ObjectIdentifier
    }

    private func waitUntil(
        timeoutSeconds: Double,
        _ predicate: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await predicate() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await predicate()
    }

    private static func isConnected(_ state: CallStateMachine.State?) -> Bool {
        if case .connected = state { return true }
        return false
    }

    private static let noConstraints = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

    /// The description without its ICE candidates: the two peer connections must not really connect.
    private static func withoutCandidates(_ description: EngineSessionDescription) -> EngineSessionDescription {
        let lines = description.sdp.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let kept = lines.filter { !$0.hasPrefix("a=candidate:") && $0 != "a=end-of-candidates" }
        return EngineSessionDescription(type: description.type, sdp: kept.joined(separator: "\r\n"))
    }

    /// Bob's device, reduced to the peer connection that answers Alice's offers.
    private func makeCalleePeerConnection() throws -> EnginePeerConnection {
        try #require(RTCSession.factory.peerConnection(
            with: EnginePeerConnectionConfiguration(),
            constraints: Self.noConstraints,
            delegate: nil
        ))
    }

    /// Bob answers the offer the session last made, and the answer reaches the session the way the
    /// app delivers it.
    private func calleeAnswersCurrentOffer(
        _ callee: EnginePeerConnection,
        session: RTCSession,
        connectionId: String
    ) async throws {
        let connection = try #require(await session.connectionManager.findConnection(with: connectionId))
        let offer = try #require(connection.peerConnection.localDescription)
        try #require(offer.type == .offer)
        try #require(connection.peerConnection.signalingState == .haveLocalOffer)

        try await callee.setRemoteDescription(Self.withoutCandidates(offer))
        let answer = try await callee.answer(for: Self.noConstraints)
        try await callee.setLocalDescription(answer)

        // The answer arrives as Bob sent it: Bob is its sender, Alice its recipient.
        var answered = connection.call
        let alice = answered.sender
        answered.sender = try #require(answered.recipients.first)
        answered.recipients = [alice]
        try await session.handleAnswer(
            call: answered,
            sdp: try SessionDescription(fromRTC: Self.withoutCandidates(answer))
        )
        try #require(connection.peerConnection.signalingState == .stable, "The answer was not applied")
    }

    /// The engine reports an ICE state with these two notifications, in this order
    /// (`EnginePeerConnection.report`).
    private func engineReportsIce(
        _ state: EngineIceConnectionState,
        to session: RTCSession,
        connectionId: String
    ) async {
        let continuation = await session.peerConnectionNotificationsContinuation
        continuation.yield(.iceConnectionStateDidChange(connectionId, state))
        continuation.yield(.standardizedIceConnectionState(connectionId, state))
    }

    /// The caller's side of a connected, answered 1:1 call that is sharing its whole screen, with
    /// the relay strategy the app configures and the session's default grace period.
    private func makeConnectedOutboundCallSharingScreen(
        options: ScreenShareOptions = ScreenShareOptions(),
        muteBeforeShare: Bool = false
    ) async throws -> SharingCall {
        let transport = Transport()
        let session = await RTCSession(
            iceServers: [],
            username: "u",
            password: "p",
            iceTransportPolicyStrategy: .allThenRelay(timeoutMilliseconds: 3_000),
            delegate: transport
        )
        let alice = try Call.Participant(secretName: "alice", nickname: "Alice", deviceId: UUID().uuidString)
        let bob = try Call.Participant(secretName: "bob", nickname: "Bob", deviceId: UUID().uuidString)
        var call = try Call(
            sharedCommunicationId: UUID().uuidString,
            sender: alice,
            recipients: [bob],
            supportsVideo: false,
            isActive: true
        )
        let connectionId = call.sharedCommunicationId
        await session.setSessionParticipant(alice)

        // Bob's device identities, as the call carries them to Alice.
        let remoteFrame = try await KeyManager().generateSenderIdentity(connectionId: connectionId, secretName: "bob")
        call.frameIdentityProps = try #require(await remoteFrame.sessionIdentity.props(symmetricKey: remoteFrame.symmetricKey))
        let remoteSignaling = try await KeyManager().generateSenderIdentity(connectionId: connectionId, secretName: "bob")
        call.signalingIdentityProps = try #require(await remoteSignaling.sessionIdentity.props(symmetricKey: remoteSignaling.symmetricKey))

        // Alice places the call with the session's public calls, in the app's order: call state
        // ready -> connecting(outbound); the signalling server's registration reply (it owns the
        // signalling keys of a call like this one); then, once Bob has answered, the direct peer
        // connection. Its first offer is made by createOffer, which stands in for
        // finishCryptoSessionCreation (that needs Bob's ciphertext); Bob answers it.
        try await session.setupCallState(call)
        try await session.startCall(call)
        var registrationReply = call
        let server = try await KeyManager().generateSenderIdentity(connectionId: connectionId, secretName: "server")
        registrationReply.signalingIdentityProps = try #require(await server.sessionIdentity.props(symmetricKey: server.symmetricKey))
        try await session.createSFUIdentity(sfuRecipientId: connectionId, call: registrationReply)
        try await session.initiateCall(with: call)
        try #require(await session.currentIceTransportSelection(for: connectionId) == .all)
        let placed = try #require(await session.connectionManager.findConnection(with: connectionId)).call
        _ = try await session.createOffer(call: placed)
        let callee = try makeCalleePeerConnection()
        try await calleeAnswersCurrentOffer(callee, session: session, connectionId: connectionId)

        // The direct path connects.
        await engineReportsIce(.connected, to: session, connectionId: connectionId)
        let connected = await waitUntil(timeoutSeconds: 5) {
            Self.isConnected(await session.callState.currentState)
        }
        try #require(connected, "The call did not reach connected")
        try #require(await session.callState.callDirection == .outbound(.voice))
        try #require(await session.didRetryWithRelay(for: connectionId) == false)

        // The app listens for "sharing / not sharing" (VideoCallViewController does the same and
        // passes it on as screenShareDidChange(isSharing:)).
        let states = Recorder()
        let stateStream = await session.localScreenShareStateStream()
        let stateTask = Task { for await isSharing in stateStream { await states.append(isSharing) } }
        try #require(await waitUntil(timeoutSeconds: 5) { await states.values.isEmpty == false })

        // Alice may have tapped "Mute" before she shares.
        if muteBeforeShare { try await session.setAudioTrack(isEnabled: false, connectionId: connectionId) }
        // Alice starts a share of the whole screen; Bob answers its offer.
        try await session.addScreenTrackToStream(
            target: .entireScreen(displayID: 1),
            options: options,
            connectionId: connectionId
        )
        try await calleeAnswersCurrentOffer(callee, session: session, connectionId: connectionId)
        let source = try #require(
            await session._macScreenCaptureSourceStorage,
            "No capture source is stored after the share started"
        )
        try #require(await waitUntil(timeoutSeconds: 5) { await states.values.last == true }, "The app was not told it is sharing")
        try #require(await session.connectionManager.findConnection(with: connectionId)?.localScreenTrack != nil)

        return SharingCall(
            session: session,
            transport: transport,
            call: call,
            connectionId: connectionId,
            states: states,
            stateTask: stateTask,
            shareCaptureSource: ObjectIdentifier(source)
        )
    }

    /// The media path is lost; after SwiftRTC's 30 s of unanswered consent checks the engine
    /// reports ICE failed. The session rebuilds the peer connection relay-only and re-offers, Bob
    /// answers, and the relayed path connects: the call goes on.
    @discardableResult
    private func loseMediaPathAndRebuildThroughRelay(_ sharing: SharingCall) async throws -> EnginePeerConnection {
        let session = sharing.session
        let transport = sharing.transport
        let connectionId = sharing.connectionId
        let offersBefore = await transport.offerCount()
        let directPeerConnection = try #require(await session.connectionManager.findConnection(with: connectionId)).peerConnection

        await engineReportsIce(.failed, to: session, connectionId: connectionId)

        let reoffered = await waitUntil(timeoutSeconds: 15) {
            let retried = await session.didRetryWithRelay(for: connectionId)
            let retrying = await session.relayFallbackRetryingConnectionIds.contains(connectionId.normalizedConnectionId)
            let sent = await transport.offerCount() > offersBefore
            return retried && !retrying && sent
        }
        try #require(reoffered, "The relay rebuild did not re-offer")
        let relayConnection = try #require(await session.connectionManager.findConnection(with: connectionId))
        try #require(relayConnection.peerConnection !== directPeerConnection, "The peer connection was not rebuilt")
        try #require(relayConnection.peerConnection.configuration.iceTransportPolicy == .relay)

        let relayCallee = try makeCalleePeerConnection()
        try await calleeAnswersCurrentOffer(relayCallee, session: session, connectionId: connectionId)
        await engineReportsIce(.connected, to: session, connectionId: connectionId)
        let settled = await waitUntil(timeoutSeconds: 5) { await session.disconnectGraceTask == nil }
        try #require(settled, "The rebuilt call did not settle as connected")
        try #require(Self.isConnected(await session.callState.currentState), "The call did not stay connected through the rebuild")
        return relayCallee
    }

    /// The share goes on for a while. Its answer armed the relay fallback timer (12 s in the app, 3 s here);
    /// that timer runs out on a call that is connected, stands down, and uses up no retry.
    private func shareGoesOnPastTheRelayFallbackTimer(_ sharing: SharingCall) async throws {
        let session = sharing.session
        let connectionId = sharing.connectionId
        try #require(await session.relayFallbackTimerIsArmed(connectionId: connectionId), "The share's answer did not arm the relay fallback timer")
        let stoodDown = await waitUntil(timeoutSeconds: 20) {
            await session.relayFallbackTimerIsArmed(connectionId: connectionId) == false
        }
        try #require(stoodDown, "The relay fallback timer did not run out")
        try #require(await session.didRetryWithRelay(for: connectionId) == false, "The timer used up the relay retry")
        try #require(Self.isConnected(await session.callState.currentState))
        try #require(await sharing.states.values.last == true, "The share did not last")
        let stored = try #require(await session._macScreenCaptureSourceStorage, "The capture did not last")
        try #require(ObjectIdentifier(stored) == sharing.shareCaptureSource)
    }

    // MARK: - The capture, and its control

    @Test("a relay rebuild during a screen share stops the capture it reports as not sharing")
    func relayRebuildDuringShare_stopsScreenCapture() async throws {
        MacScreenCaptureSource.startCaptureForTesting = {}
        defer { MacScreenCaptureSource.startCaptureForTesting = nil }
        let sharing = try await makeConnectedOutboundCallSharingScreen()
        let session = sharing.session
        let states = sharing.states

        try await shareGoesOnPastTheRelayFallbackTimer(sharing)
        try await loseMediaPathAndRebuildThroughRelay(sharing)

        let toldNotSharing = await waitUntil(timeoutSeconds: 5) { await states.values.last == false }
        let told = await states.values
        #expect(toldNotSharing, "Expected the app to be told the share ended, got \(told)")
        // The rebuilt connection sends no screen: "not sharing" is true of the call itself.
        let rebuilt = try #require(await session.connectionManager.findConnection(with: sharing.connectionId))
        let screenSenders = rebuilt.peerConnection.senders.filter {
            $0.track?.trackId.hasPrefix(RTCSession.screenTrackPrefix) == true
        }
        #expect(rebuilt.localScreenTrack == nil, "The rebuilt connection still has a screen track")
        #expect(screenSenders.isEmpty, "The rebuilt connection still has a screen sender")
        let stored = await session._macScreenCaptureSourceStorage
        let captureSourceIsStored = stored != nil
        let isTheSharesSource = stored.map { ObjectIdentifier($0) == sharing.shareCaptureSource } ?? false
        #expect(
            captureSourceIsStored == false,
            "The app was told it is not sharing (\(told)), but the screen capture was never stopped: its source is still stored (the one the share started: \(isTheSharesSource))"
        )

        sharing.stateTask.cancel()
        await session.shutdown(with: sharing.call)
    }

    @Test("control: stopping the share the normal way stops the capture")
    func normalStopDuringShare_stopsScreenCapture() async throws {
        MacScreenCaptureSource.startCaptureForTesting = {}
        defer { MacScreenCaptureSource.startCaptureForTesting = nil }
        let sharing = try await makeConnectedOutboundCallSharingScreen()
        let session = sharing.session
        let states = sharing.states

        try await shareGoesOnPastTheRelayFallbackTimer(sharing)

        // Alice taps "Stop Share".
        await session.removeScreenTrackFromStream(connectionId: sharing.connectionId)

        let toldNotSharing = await waitUntil(timeoutSeconds: 5) { await states.values.last == false }
        let told = await states.values
        #expect(toldNotSharing, "Expected the app to be told the share ended, got \(told)")
        let stored = await session._macScreenCaptureSourceStorage
        let captureSourceIsStored = stored != nil
        let isTheSharesSource = stored.map { ObjectIdentifier($0) == sharing.shareCaptureSource } ?? false
        #expect(
            captureSourceIsStored == false,
            "The app was told it is not sharing (\(told)), but the screen capture was never stopped: its source is still stored (the one the share started: \(isTheSharesSource))"
        )

        sharing.stateTask.cancel()
        await session.shutdown(with: sharing.call)
    }

    // MARK: - A share with system sound

    private static var voiceProcessingIsBypassed: Bool {
        RTCSession.factory.audioDeviceModule.isVoiceProcessingBypassed
    }

    @Test("a relay rebuild during a share with system sound ends the shared sound too")
    func relayRebuildDuringSystemAudioShare_endsSystemAudioShare() async throws {
        MacScreenCaptureSource.startCaptureForTesting = {}
        defer { MacScreenCaptureSource.startCaptureForTesting = nil }
        try #require(Self.voiceProcessingIsBypassed == false)
        let sharing = try await makeConnectedOutboundCallSharingScreen(options: ScreenShareOptions(shareSystemAudio: true))
        let session = sharing.session
        let key = sharing.connectionId.normalizedConnectionId
        try #require(await session.systemAudioShareActiveConnectionIds.contains(key), "The share did not begin system audio")
        try #require(Self.voiceProcessingIsBypassed, "The share did not bypass voice processing")

        try await loseMediaPathAndRebuildThroughRelay(sharing)

        #expect(
            await session.systemAudioShareActiveConnectionIds.contains(key) == false,
            "The session still counts a system-audio share for this call after the rebuild"
        )
        #expect(Self.voiceProcessingIsBypassed == false, "Voice processing is still bypassed after the rebuild")

        sharing.stateTask.cancel()
        await session.shutdown(with: sharing.call)
        #expect(Self.voiceProcessingIsBypassed == false, "Voice processing is still bypassed after the call ended")
        if Self.voiceProcessingIsBypassed { RTCSession.deactivateSystemAudioCaptureProcessing() }
    }

    @Test("control: stopping a share with system sound the normal way ends the shared sound")
    func normalStopDuringSystemAudioShare_endsSystemAudioShare() async throws {
        MacScreenCaptureSource.startCaptureForTesting = {}
        defer { MacScreenCaptureSource.startCaptureForTesting = nil }
        try #require(Self.voiceProcessingIsBypassed == false)
        let sharing = try await makeConnectedOutboundCallSharingScreen(options: ScreenShareOptions(shareSystemAudio: true))
        let session = sharing.session
        let key = sharing.connectionId.normalizedConnectionId
        try #require(await session.systemAudioShareActiveConnectionIds.contains(key), "The share did not begin system audio")
        try #require(Self.voiceProcessingIsBypassed, "The share did not bypass voice processing")

        await session.removeScreenTrackFromStream(connectionId: sharing.connectionId)

        #expect(
            await session.systemAudioShareActiveConnectionIds.contains(key) == false,
            "The session still counts a system-audio share for this call after the stop"
        )
        #expect(Self.voiceProcessingIsBypassed == false, "Voice processing is still bypassed after the stop")

        sharing.stateTask.cancel()
        await session.shutdown(with: sharing.call)
        if Self.voiceProcessingIsBypassed { RTCSession.deactivateSystemAudioCaptureProcessing() }
    }
    // MARK: - A muted microphone

    @Test("a muted microphone stays muted through a relay rebuild")
    func mutedMicrophoneStaysMutedThroughRelayRebuild() async throws {
        MacScreenCaptureSource.startCaptureForTesting = {}
        defer { MacScreenCaptureSource.startCaptureForTesting = nil }
        let sharing = try await makeConnectedOutboundCallSharingScreen()
        let session = sharing.session

        // Alice taps "Mute".
        try await session.setAudioTrack(isEnabled: false, connectionId: sharing.connectionId)
        let direct = try #require(await session.connectionManager.findConnection(with: sharing.connectionId))
        try #require(await session.isLocalAudioEgressDisabled(on: direct), "The mute did not take")

        try await loseMediaPathAndRebuildThroughRelay(sharing)

        let rebuilt = try #require(await session.connectionManager.findConnection(with: sharing.connectionId))
        #expect(
            await session.isLocalAudioEgressDisabled(on: rebuilt),
            "The rebuilt connection sends the microphone although Alice muted it"
        )

        sharing.stateTask.cancel()
        await session.shutdown(with: sharing.call)
    }

    /// A share with system sound that starts while muted keeps the audio sender on and silences
    /// the microphone itself. When the rebuild ends that share, the mute must still hold.
    @Test("a share with system sound started while muted leaves the microphone muted after a relay rebuild")
    func shareWithSystemAudioStartedMuted_staysMutedAfterRelayRebuild() async throws {
        MacScreenCaptureSource.startCaptureForTesting = {}
        defer { MacScreenCaptureSource.startCaptureForTesting = nil }
        try #require(Self.voiceProcessingIsBypassed == false)
        let sharing = try await makeConnectedOutboundCallSharingScreen(
            options: ScreenShareOptions(shareSystemAudio: true),
            muteBeforeShare: true
        )
        let session = sharing.session

        try await loseMediaPathAndRebuildThroughRelay(sharing)

        let rebuilt = try #require(await session.connectionManager.findConnection(with: sharing.connectionId))
        #expect(
            await session.isLocalAudioEgressDisabled(on: rebuilt),
            "The rebuilt connection sends the microphone although Alice had muted it before sharing"
        )

        sharing.stateTask.cancel()
        await session.shutdown(with: sharing.call)
        if Self.voiceProcessingIsBypassed { RTCSession.deactivateSystemAudioCaptureProcessing() }
    }
}
#endif
