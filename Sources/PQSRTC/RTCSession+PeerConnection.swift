//
//  RTCSession+PeerConnection.swift
//  pqs-rtc
//
//  Created by Cole M on 12/2/25.
//
//  Copyright (c) 2025 NeedleTails Organization.
//
//  This project is licensed under the MIT License.
//
//  See the LICENSE file for more information.
//
//
//  This file is part of the PQSRTC SDK, which provides
//  Frame Encrypted VoIP Capabilities
//

import Foundation
import DoubleRatchetKit
#if os(iOS)
import AVFoundation
#endif
#if canImport(WebRTC)
import WebRTC
#endif

extension RTCSession {

    // MARK: - SFU (group call) video sender limits
#if canImport(WebRTC) && !os(Android)
    /// Applies conservative send limits for SFU/group calls.
    ///
    /// Rationale: `swift-sfu` does not transcode, and offers show no simulcast layers.
    /// If iOS publishes at too high a bitrate for the real uplink, receivers can freeze
    /// until keyframes (loss/jitter + PLI recovery). Capping sender egress is the highest
    /// impact fix for the "remote video freeze/burst" symptom on poor uplinks.
    private func applySfuVideoSenderLimitsIfNeeded(sender: RTCRtpSender, call: Call) {
        // Only enforce for SFU/group calls (our convention: connection id prefixed with "#").
        // Avoid changing plain P2P behavior unless explicitly needed.
        guard sender.track?.kind == kRTCMediaStreamTrackKindVideo else { return }

        let isOneToOneSfu = Self.isTrueOneToOneSfuRoom(call: call)
        // Start conservative until candidate-pair stats are available; the adaptive loop ramps up.
        let cfg = sfuAdaptiveConfig(for: call)
        let targets = RTCAdaptiveVideoTargets.conservativeStartupTargets(
            cfg: cfg,
            isOneToOneSfu: isOneToOneSfu
        )

        let params = sender.parameters
        guard !params.encodings.isEmpty else { return }

        for encoding in params.encodings {
            // Keep existing active/priority semantics; set a *starting* ceiling only.
            // The adaptive send loop will raise/lower these as network conditions change.
            if encoding.maxBitrateBps == nil {
                encoding.maxBitrateBps = NSNumber(value: targets.maxBitrateBps)
            }
            if encoding.maxFramerate == nil {
                encoding.maxFramerate = NSNumber(value: targets.maxFramerate)
            }
            encoding.scaleResolutionDownBy = NSNumber(value: targets.scaleResolutionDownBy)
        }
        sender.parameters = params
    }

#endif

    /// Immediately releases local camera, microphone, and screen-capture resources for an ending call.
    ///
    /// This is intentionally separate from full signaling/peer-connection teardown so UI end actions
    /// can reclaim device access before transport `didEnd` or remote cleanup finishes.
    public func releaseLocalMediaResourcesForCallEnding(call: Call?) async {
        // Releases by room id, which a same-room rejoin shares: never strip the live attempt.
        guard await !shouldSkipShutdownForLiveAttempt(call) else { return }
        shouldOffer = false

#if os(iOS) || os(macOS)
        for (_, renderer) in localPreviewCaptureRenderersByConnectionId {
            await renderer.stopCaptureSession()
            await renderer.setCapture(nil)
        }
#endif

        let connectionIds = await localMediaReleaseConnectionIds(for: call)
        for connectionId in connectionIds {
            // The call is ending: the ICE relay-only fallback must stand down NOW, before the
            // (potentially slow) transport end_call notification and full teardown complete.
            // Otherwise an ICE-failed event during that window "recovers" the ended call —
            // rebuilding the peer connection and re-activating the audio session (observed in
            // production as a ~60s zombie call that re-opened the mic after the user hung up).
            clearFallbackState(connectionId: connectionId)
            await endSystemAudioShareEgressIfNeeded(connectionId: connectionId)
            await releaseLocalMediaResourcesForCallEnding(connectionId: connectionId)
        }

#if os(iOS)
        setAudio(false)
        do {
            try deactivateAudioSession(session: AVAudioSession.sharedInstance())
        } catch {
            logger.log(level: .warning, message: "⚠️ Failed to deactivate AVAudioSession while releasing local media: \(error.localizedDescription)")
        }
#elseif os(Android)
        rtcClient.setAudioEnabled(false)
        rtcClient.stopLocalVideo()
        rtcClient.stopScreenCapture()
        rtcClient.releaseAllSurfaceRenderers()
#endif

        logger.log(level: .info, message: "Released local media resources for ending call: \(call?.sharedCommunicationId ?? "<none>")")
    }

    private func localMediaReleaseConnectionIds(for call: Call?) async -> [String] {
        var ids: [String] = []

        func append(_ rawId: String?) {
            let normalized = rawId?.trimmingCharacters(in: .whitespacesAndNewlines).normalizedConnectionId ?? ""
            guard !normalized.isEmpty, !ids.contains(normalized) else { return }
            ids.append(normalized)
        }

        append(call?.sharedCommunicationId)
        append(call?.resolvedChannelWireId)

        if ids.isEmpty {
            for connection in await connectionManager.findAllConnections() {
                append(connection.id)
            }
        }

        return ids
    }

    private func releaseLocalMediaResourcesForCallEnding(connectionId rawConnectionId: String) async {
        let connectionId = rawConnectionId.trimmingCharacters(in: .whitespacesAndNewlines).normalizedConnectionId
        guard !connectionId.isEmpty else { return }

        guard var connection = await connectionManager.findConnection(with: connectionId) else {
            logger.log(level: .debug, message: "No connection found while releasing local media for ending call: \(connectionId)")
            return
        }

        stopAdaptiveVideoSend(connectionId: connectionId)

#if os(Android)
        rtcClient.setAudioEnabled(false)
        rtcClient.stopLocalVideo()
        rtcClient.stopScreenCapture()
        let hadLocalScreenTrack = connection.localScreenTrack != nil
        connection.localVideoTrack = nil
        connection.localScreenTrack = nil
        if hadLocalScreenTrack {
            notifyLocalScreenShareChanged(isSharing: false)
        }
        await connectionManager.updateConnection(id: connectionId, with: connection)
        rtcClient.retireCurrentNativePeerConnection(connection.peerConnection)
#elseif canImport(WebRTC)
        if connection.localAudioTrack != nil {
            await setTrackEnabled(WebRTC.RTCAudioTrack.self, isEnabled: false, with: connection)
        }
        if connection.localVideoTrack != nil {
            await setTrackEnabled(WebRTC.RTCVideoTrack.self, isEnabled: false, with: connection)
        }

        // Capture injection was unbound by the caller and tracks are disabled above; let
        // encrypted frames already in the sender transformer pipeline drain before the
        // senders below are removed.
        await drainAppleSenderFrameTransformersBeforeSenderTeardown()

        for sender in connection.peerConnection.senders {
            guard let kind = sender.track?.kind,
                  kind == kRTCMediaStreamTrackKindAudio || kind == kRTCMediaStreamTrackKindVideo
            else { continue }

            let params = sender.parameters
            if !params.encodings.isEmpty {
                for encoding in params.encodings {
                    encoding.isActive = false
                }
                sender.parameters = params
            }

            if !connection.peerConnection.removeTrack(sender) {
                logger.log(level: .debug, message: "Unable to remove \(kind) sender while releasing local media for ending call: \(connectionId)")
            }
        }

        if connection.localScreenTrack != nil, let captureSource = screenCaptureSourceForCurrentPlatform {
            await stopPlatformScreenCapture(captureSource)
        }
        let hadLocalScreenTrack = connection.localScreenTrack != nil
        connection.rtcVideoCaptureWrapper = nil
        connection.screenCaptureWrapper = nil
        connection.localVideoTrack = nil
        connection.localAudioTrack = nil
        connection.localScreenTrack = nil
        if hadLocalScreenTrack {
            notifyLocalScreenShareChanged(isSharing: false)
        }

        await connectionManager.updateConnection(id: connectionId, with: connection)
#endif
    }

    /// WebRTC SDP tokens like msid stream/track identifiers must not contain certain characters
    /// (notably `#`), or native SDP parsing can fail on the SFU side.
    ///
    /// We keep `connection.id` unchanged for signaling/crypto, but sanitize what we embed into
    /// streamIds so the generated SDP is always parseable.
    private func sdpSafeStreamId(for rawId: String) -> String {
        // Conservative: replace anything outside [A-Za-z0-9._-] with underscore.
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let sanitized = rawId.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return "streamId_" + String(sanitized)
    }
    
    /// Creates and configures a new peer connection for a call.
    ///
    /// This helper constructs the platform-appropriate `RTCPeerConnection` (Apple WebRTC or the
    /// Android client wrapper), registers the delegate bridge used to surface peer connection events,
    /// and attaches local media tracks.
    ///
    /// If `willFinishNegotiation` is `false`, this method also performs the cryptographic message-key
    /// setup needed for frame-encrypted media before returning.
    ///
    /// - Parameters:
    ///   - call: The call context used to derive the connection identifier and media capabilities.
    ///   - sender: The local participant identifier used for call/session routing.
    ///   - recipient: The remote participant identifier used for call/session routing.
    ///   - localIdentity: The local cryptographic identity material for this connection.
    ///   - sessionIdentity: The per-connection session identity used by the ratchet/key manager.
    ///   - willFinishNegotiation: If `true`, defers message-key setup so the caller can complete
    ///     negotiation first.
    /// - Returns: A fully created `RTCConnection` registered with the connection manager.
    /// - Throws: `RTCErrors` or platform-specific errors if the peer connection or media setup fails.
    public func createPeerConnection(
        with call: Call,
        sender: String,
        recipient: String,
        localIdentity: ConnectionLocalIdentity,
        policyOverride: RTCIceTransportSelection? = nil,
        willFinishNegotiation: Bool = false
    ) async throws -> RTCConnection {
        logger.log(level: .info, message: "Creating peer connection with id: \(call.sharedCommunicationId), hasVideo: \(call.supportsVideo)")
        // Validate input parameters
        guard !call.sharedCommunicationId.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty else {
            throw RTCErrors.invalidConfiguration("Connection ID cannot be empty")
        }
        
        let localKeys = localIdentity.localKeys
        let symmetricKey = localIdentity.symmetricKey
        let sessionIdentity = localIdentity.sessionIdentity
        let selectedIcePolicy = policyOverride ?? iceTransportSelection(for: call.sharedCommunicationId)
        await registerFallbackStateIfNeeded(
            call: call,
            sender: sender,
            recipient: recipient,
            localIdentity: localIdentity,
            policyOverride: selectedIcePolicy)
        
        var connection: RTCConnection?
#if os(Android)
        let delegateWrapper = RTCPeerConnectionDelegateWrapper(
            connectionId: call.sharedCommunicationId,
            logger: logger,
            continuation: peerConnectionNotificationsContinuation)
        rtcClient.setEventDelegate(delegateWrapper.delegate)
        delegateWrapper.delegate?.setRTCClient(rtcClient)
        
        // Create media constraints similar to iOS configuration
        let constraints = rtcClient.createConstraints(
            optional: [
                "DtlsSrtpKeyAgreement": "true",
                "googDscp": "true"
            ]
        )
        do {
            logger.log(level: .info, message: "Creating peer connection with id: \(call.sharedCommunicationId), hasVideo: \(call.supportsVideo)")
            // Initialize the factory with ICE servers (now properly configured)
            let peerConnection = try self.rtcClient.initializeFactory(
                iceServers: self.iceServers,
                username: self.username,
                password: self.password,
                iceTransportPolicy: selectedIcePolicy)
            logger.log(level: .info, message: "Successfully initialized factory for connection: \(call.sharedCommunicationId)")
            
            connection = RTCConnection(
                id: call.sharedCommunicationId,
                peerConnection: RTCPeerConnection(peerConnection),
                delegateWrapper: delegateWrapper,
                sender: sender,
                recipient: recipient,
                localKeys: localKeys,
                symmetricKey: symmetricKey,
                sessionIdentity: sessionIdentity,
                call: call)
            
            logger.log(level: .info, message: "Successfully created RTCConnection: \(call.sharedCommunicationId)")
        } catch {
            logger.log(level: .error, message: "There was an error creating the peer connection: \(error)")
            throw error  // Re-throw to prevent continuing with nil connection
        }
        logger.log(level: .info, message: "Connection created: \(String(describing: connection))")
#elseif canImport(WebRTC)
        let config = WebRTC.RTCConfiguration()
        let iceServers = [
            WebRTC.RTCIceServer(
                urlStrings: self.iceServers,
                username: self.username,
                credential: self.password)
        ]
        config.iceTransportPolicy = selectedIcePolicy == .relay ? .relay : .all
        config.iceServers = iceServers
        // Unified plan is more superior than planB
        config.sdpSemantics = .unifiedPlan
        config.enableDscp = true
        // gatherContinually will let WebRTC to listen to any network changes and send any new candidates to the other client
        config.continualGatheringPolicy = .gatherContinually
        
        // Define media constraints. DtlsSrtpKeyAgreement is required to be true to be able to connect with web browsers.
        let constraints = WebRTC.RTCMediaConstraints(mandatoryConstraints: nil,
                                                     optionalConstraints: [
                                                        "DtlsSrtpKeyAgreement": kRTCMediaConstraintsValueTrue,
                                                        "googDscp" : kRTCMediaConstraintsValueTrue])
        
        let delegateWrapper = RTCPeerConnectionDelegateWrapper(
            connectionId: call.sharedCommunicationId,
            logger: self.logger,
            continuation: peerConnectionNotificationsContinuation)
        
        // Apple Platform WebRTC peer connection creation
        // The verifier lets `turns:` servers with certificates from the system's trusted
        // roots work; WebRTC's own root list has no Let's Encrypt root. It starts its own
        // system-validated TLS connections to those servers now, before ICE gathering.
        guard let createdPeerConnection = RTCSession.factory.peerConnection(
            with: config,
            constraints: constraints,
            certificateVerifier: TurnTLSCertificateVerifier(iceServerURLs: self.iceServers),
            delegate: delegateWrapper.delegate
        ) else {
            logger.log(level: .error, message: "Failed to create RTCPeerConnection")
            throw RTCErrors.mediaError("Failed to create RTCPeerConnection")
        }
        
        createdPeerConnection.delegate = delegateWrapper.delegate
        
        connection = RTCConnection(
            id: call.sharedCommunicationId,
            peerConnection: createdPeerConnection,
            delegateWrapper: delegateWrapper,
            sender: sender,
            recipient: recipient,
            localKeys: localKeys,
            symmetricKey: symmetricKey,
            sessionIdentity: sessionIdentity,
            call: call)
#endif
        
#if os(iOS)
        if self.shouldSkipPrePeerConnectionConfigureAudioSession {
            logger.log(
                level: .info,
                message: "Skipping configureAudioSession before tracks (AVAudioSession already active with manual WebRTC audio)")
        } else {
            do {
                try self.configureAudioSession(supportsVideo: call.supportsVideo)
            } catch {
                logger.log(level: .error, message: "Failed to configure audio session: \(error)")
                throw RTCErrors.mediaError("Failed to configure audio session: \(error.localizedDescription)")
            }
        }
#endif
        
        guard var connection else {
            logger.log(level: .error, message: "Failed to create RTCPeerConnection")
            throw RTCErrors.mediaError("Failed to create RTCPeerConnection")
        }
        
        // Add connection to manager BEFORE adding tracks to ensure notifications work
        await connectionManager.addConnection(connection)
        
        // Start notification handling if not already running
        handleNotificationsStream()
        
        #if os(Android)
        // Android-specific ordering: attach local media before emitting the ciphertext handshake.
        //
        // On Android, the app can receive the peer's `call_cipher` quickly enough that
        // `finishCryptoSessionCreation(...)` starts building the offer while this method is still
        // preparing the local PeerConnection. If we send ciphertext first, the offer path can race
        // ahead with audio-only state and never publish the video sender.
        connection = try await self.addAudioToStream(with: connection)
        if call.supportsVideo {
            connection = try await self.addVideoToStream(with: connection)
        }
        #else
        // Add audio and video tracks (this may trigger notifications immediately)
        connection = try await self.addAudioToStream(with: connection)
        if call.supportsVideo {
            connection = try await self.addVideoToStream(with: connection)
        }
        #endif

        if call.supportsVideo {
            connection = ensureGroupCallScreenSlotReserved(with: connection)
        }
        
        // Update connection in manager with any changes from adding tracks
        await connectionManager.updateConnection(id: connection.id, with: connection)

        // Apply any pending local video enabled state that was requested before the connection existed.
        let normalizedId = connection.id.normalizedConnectionId
        if let pendingVideoEnabled = pendingVideoEnabledByConnectionId.removeValue(forKey: normalizedId)
            ?? pendingVideoEnabledByConnectionId.removeValue(forKey: connection.id) {
            await setVideoTrack(isEnabled: pendingVideoEnabled, connectionId: normalizedId)
        }
        if let pendingAudioEnabled = pendingAudioEnabledByConnectionId.removeValue(forKey: normalizedId)
            ?? pendingAudioEnabledByConnectionId.removeValue(forKey: connection.id) {
            do {
                try await setAudioTrack(isEnabled: pendingAudioEnabled, connectionId: normalizedId)
            } catch {
                logger.log(level: .warning, message: "Failed to apply buffered audio enabled=\(pendingAudioEnabled) for \(normalizedId): \(error)")
            }
        }
        
        logger.log(level: .info, message: "Successfully created peer connection with id: \(call.sharedCommunicationId) policy=\(selectedIcePolicy.rawValue)")

        if !willFinishNegotiation {
            // Once the PeerConnection and local media senders exist, perform the ciphertext
            // handshake and provision the local sender frame key.
            if let latestConnection = await connectionManager.findConnection(with: connection.id) {
                connection = latestConnection
            }
            // Ephemeral 1:1-over-SFU must not derive a sender key from the provisional room
            // identity at PC creation. The caller bootstraps after `call_answered`; the answerer
            // bootstraps in `receiveCiphertext` after the caller's `call_cipher` arrives.
            if Self.isTrueOneToOneSfuRoom(call: call) {
                logger.log(
                    level: .info,
                    message: "1:1 SFU: deferring sender call_cipher at PeerConnection creation connId=\(connection.id)"
                )
            } else {
                try await setMessageKey(connection: connection, call: call)
            }
            if let foundConnection = await connectionManager.findConnection(with: connection.id) {
                connection = foundConnection
            }
        }

        await setConnectingIfReady(call: call, callDirection: inferredCallDirection(for: call))
        return connection
    }
    
    /// Tears down the session and releases all call-related resources.
    ///
    /// This is the terminal cleanup path for the `RTCSession` instance. It ends any active call,
    /// finishes state streams, closes all peer connections, cancels internal tasks, and clears
    /// crypto/key state so the next call starts from a clean slate.
    ///
    /// - Parameter call: The call to end. If `nil`, the session attempts to close any remaining
    ///   connections as a fallback.
    public func shutdown(
        with call: Call?,
        endState: CallStateMachine.EndState = .userInitiated
    ) async {
        // Await before the in-progress check: check and claim must not straddle a suspension,
        // or an overlapping shutdown runs a second teardown after this one resumed waiters.
        let skipForLiveAttempt = await shouldSkipShutdownForLiveAttempt(call)
        if isCallTeardownInProgress {
            await waitForCallTeardownIfNeeded()
            return
        }
        if skipForLiveAttempt {
            logger.log(
                level: .warning,
                message: "Skipping RTC shutdown for ended attempt \(call?.id.uuidString ?? "nil"); live attempt owns this room"
            )
            return
        }
        beginCallTeardown()
        defer { finishCallTeardown() }

    #if os(Android)
        // finishEndConnection removes the connection; the reset below must still leave a newer
        // call's PeerConnection alone.
        var ownPeerConnection: RTCPeerConnection?
        if let call {
            ownPeerConnection = await connectionManager.findConnection(with: call.sharedCommunicationId)?.peerConnection
        }
    #endif

        await releaseLocalMediaResourcesForCallEnding(call: call)

        // Stop background consumers first so we don't process late callbacks
        // while tearing down peer connections.
        shouldOffer = false
        setHandshakeComplete(false)
        stateTaskGeneration &+= 1
        stateTask?.cancel()
        stateTask = nil
        // Retire peer-notifications consumer. Bump generation and yield a `nil` wake-up so any
        // lingering consumer can observe cancellation/mismatch and exit.
        notificationsTaskGeneration &+= 1
        peerConnectionNotificationsContinuation.yield(nil)
        notificationsTask?.cancel()
        notificationsTask = nil

        // Recreate the notifications stream so subsequent calls start with a fresh pipeline.
        // This is critical for sequential-call reliability when the previous stream has
        // terminated (observed via consumer immediately exiting on call #2).
        resetPeerConnectionNotificationsStream()

        // Prefer idempotent teardown: `shutdown(with:)` can be invoked multiple times from
        // different end-call triggers (e.g. signaling end_call + CallKit). The rest of
        // `shutdown(with:)` still performs a full reset.
        await finishEndConnection(currentCall: call, force: true, endState: endState)

        // Close any remaining peer connections and notify delegates.
        // (Normally `finishEndConnection` already removed them, but keep this as a safety net.)
        let remainingConnections = await connectionManager.findAllConnections()
        for connection in remainingConnections {
            await connection.delegateWrapper.delegate?.shutdown()
    #if os(Android)
            // Android cleanup is centralized on the shared AndroidRTCClient.
    #else
            connection.peerConnection.delegate = nil
            connection.peerConnection.close()
    #endif
        }

    #if os(Android)
        self.rtcClient.resetPeerConnectionForRetry(ownPeerConnection)
        self.rtcClient.resetFrameKeyProviderForHangup()
        logger.log(level: .info, message: "Did reset AndroidRTCClient during shutdown")
    #endif

    #if os(iOS)
        // Disable WebRTC audio playout/recording and deactivate AVAudioSession so the next call starts clean.
        setAudio(false)
        do {
            try deactivateAudioSession(session: AVAudioSession.sharedInstance())
        } catch {
            logger.log(level: .warning, message: "⚠️ Failed to deactivate AVAudioSession during shutdown: \(error.localizedDescription)")
        }
    #endif

        // Stop any active screen capture source.
        if let source = screenCaptureSourceForCurrentPlatform {
            await stopPlatformScreenCapture(source)
        }

        // Finish all remote track stream continuations so observers exit cleanly.
        finishAllRemoteScreenTrackStreams()
        finishAllRemoteParticipantTrackStreams()

        // Clear any session-level pending buffers/caches.
        cancelAllBufferedCandidateDrains()
        iceDequeByConnectionId.removeAll()
        readyForCandidatesByConnectionId.removeAll()
        iceConnectedOrCompletedConnectionIds.removeAll()
        pendingSfuGroupMediaReadyKeys.removeAll()
        essentialOutboundInFlightCountByConnectionId.removeAll()
        pendingRemoteVideoRenderersByConnectionId.removeAll()
        remoteParticipantVideoRendererAttachedTrackIdByKey.removeAll()
#if os(iOS) || os(macOS)
        localPreviewCaptureRenderersByConnectionId.removeAll()
#endif
#if canImport(WebRTC)
        pendingAppleDeferredReceiveFrameKeyContextByNormalizedConnectionId.removeAll()
#endif
#if os(Android)
        pendingLocalVideoRenderersByConnectionId.removeAll()
#endif

#if canImport(WebRTC)
        // Stop outbound RTP stats loops (diagnostic only).
        for (_, task) in outboundRtpStatsTasksByConnectionId {
            task.cancel()
        }
        outboundRtpStatsTasksByConnectionId.removeAll()
#endif

        // Retire the current crypto-stack generation (terminal DoubleRatchetKit shutdown) and
        // clear all crypto/key state so the next call starts from a clean slate. Rebuild the
        // next generation on this hangup event so offer/key install does not hit a retired stack.
        let generationAtEntry = cryptoStackGeneration
        await retireCryptoStackGeneration()
        let retiredLiveStack = CallTeardownOwnershipPolicy.shouldRetireCryptoStack(
            teardownGeneration: generationAtEntry,
            liveGeneration: cryptoStackGeneration
        )
        if retiredLiveStack {
            await keyManager.clearAll()
            await pcKeyManager.clearAll()
            await connectionManager.removeAllConnections()
            prepareCryptoStackForNextCallIfNeeded()
        } else {
            logger.log(
                level: .warning,
                message: "Preserving live crypto keys and connections; generation advanced during teardown"
            )
        }
    #if os(Android)
        if retiredLiveStack {
            didStartReceiving = false
            remoteViewData.removeAll()
        }
    #endif

    #if DEBUG
        if retiredLiveStack {
            let remainingConnectionCount = await connectionManager.findAllConnections().count
            assert(remainingConnectionCount == 0, "RTCSession shutdown should leave zero connections (found: \(remainingConnectionCount))")
            assert(inboundCandidateConsumers.isEmpty, "RTCSession shutdown should clear inbound candidate buffers")
            assert(pcStateByConnectionId.isEmpty, "RTCSession shutdown should clear per-connection pcState")
            assert(pcState == .none, "RTCSession shutdown should reset pcState to .none")
        }
    #endif
    }
    
    /// Adds audio to a stream with proper error handling
    /// - Parameter connection: The connection to add audio to
    /// - Returns: Updated connection with audio track
    /// - Throws: AudioError if audio addition fails
    func addAudioToStream(with connection: RTCConnection) async throws -> RTCConnection {
        logger.log(level: .info, message: "Adding audio to stream for connection: \(connection.id)")
        
        do {
#if !os(Android)
            var updated = connection
            let audioTrack = try self.createAudioTrack(with: connection)
            updated.localAudioTrack = audioTrack

            // Add audio track to peer connection and capture the returned sender
            // IMPORTANT (SFU + E2EE):
            // The streamId is used by remote receivers to identify the track owner in Unified Plan.
            // Using `connection.id` (room id) collapses all participants into the same stream id.
            // Use the local participant id instead so receivers can map streamIds -> sender.
            let streamId = sdpSafeStreamId(for: connection.localParticipantId)
            let maybeAudioSender = updated.peerConnection.add(audioTrack, streamIds: [streamId])

            let manager = connectionManager as RTCConnectionManager
            var persistedViaCryptor = false
            // CRITICAL: Create sender FrameCryptor using the returned sender
            // This ensures frames are encrypted from the start, without relying on async sender discovery
            if let audioSender = maybeAudioSender, updated.audioSenderCryptor == nil {
                do {
                    if enableEncryption {
                        // Pass `updated` so `localAudioTrack` is stored with the same write as the cryptor.
                        try await self.createEncryptedFrame(connection: updated, kind: .audioSender(audioSender))
                        persistedViaCryptor = true
                    }
                } catch {
                    logger.log(level: .warning, message: "⚠️ Failed to create audio sender FrameCryptor immediately - will retry in addedStream: \(error)")
                }
            } else if maybeAudioSender == nil {
                logger.log(level: .warning, message: "⚠️ Failed to obtain audio sender from peerConnection.add - will rely on addedStream fallback")
            }
            if !persistedViaCryptor {
                await manager.updateConnection(id: updated.id, with: updated)
            }
            logger.log(level: .info, message: "Successfully added audio to stream for connection: \(connection.id)")
            if let latest = await manager.findConnection(with: updated.id) {
                return latest
            }
            return updated
#elseif os(Android)
            // Create audio track
            let audioTrack = try await self.createAudioTrack(with: connection)
            // Use NeedleTailRTC's prepareAudioSendRecv method to handle audio track addition
            try await self.rtcClient.prepareAudioSendRecv(id: connection.id)
            // Mirror Apple: attach sender FrameCryptors as soon as track is added (E2EE).
            if enableEncryption && rtcClient.isFrameKeyProviderReady() {
                try await createEncryptedFrame(connection: connection)
            } else if enableEncryption {
                logger.log(level: .debug, message: "Skipping early audio sender cryptor attach until Android key provider is ready")
            }
            logger.log(level: .info, message: "Successfully added audio to stream for connection: \(connection.id)")
            return connection
#endif
            
        } catch let error as AudioError {
            logger.log(level: .error, message: "Failed to add audio to stream: \(error.localizedDescription)")
            throw error
        } catch {
            logger.log(level: .error, message: "Unexpected error adding audio to stream: \(error)")
            throw AudioError.audioTrackCreationFailed("Failed to add audio to stream: \(error.localizedDescription)")
        }
    }
    
    /// Adds video to a stream with proper error handling
    /// - Parameter connection: The connection to add video to
    /// - Returns: Updated connection with video track
    /// - Throws: RTCErrors if video addition fails
    public func addVideoToStream(with connection: RTCConnection) async throws -> RTCConnection {
        logger.log(level: .info, message: "Adding video to stream for connection: \(connection.id)")
        
        do {
            var updatedConnection = connection
            
#if !os(Android)
            // Create local video track for Apple platforms
            let (videoTrack, returnedConnection) = try await self.createLocalVideoTrack(with: connection)
            // Use the returned updated connection so we keep rtcVideoCaptureWrapper
            updatedConnection = returnedConnection
            updatedConnection.localVideoTrack = videoTrack.track
            let id = sdpSafeStreamId(for: connection.localParticipantId)
            // Add video track to peer connection and capture the returned sender
            let maybeVideoSender = updatedConnection.peerConnection.add(videoTrack.track, streamIds: [id])

#if canImport(WebRTC) && !os(Android)
            // Apply SFU/group-call sender caps and codec preferences immediately.
            // This prevents iOS from overshooting uplink defaults before negotiation settles.
            if updatedConnection.id.isGroupCall, let videoSender = maybeVideoSender {
                applySfuVideoSenderLimitsIfNeeded(sender: videoSender, call: updatedConnection.call)
            }
#endif
            
            // CRITICAL: Create sender FrameCryptor using the returned sender
            // This ensures frames are encrypted from the start, without relying on async sender discovery
            if let videoSender = maybeVideoSender, updatedConnection.videoSenderCryptor == nil {
                do {
                    if enableEncryption {
                        try await self.createEncryptedFrame(connection: updatedConnection, kind: .videoSender(videoSender))
                    }
                } catch {
                    logger.log(level: .warning, message: "⚠️ Failed to create sender FrameCryptor immediately - will retry in addedStream: \(error)")
                }
            } else if maybeVideoSender == nil {
                logger.log(level: .warning, message: "⚠️ Failed to obtain video sender from peerConnection.add - will rely on addedStream fallback")
            }
#else
            // Android: Let prepareVideoSendRecv handle complete setup (track creation + peer connection)
            updatedConnection.localVideoTrack = try self.rtcClient.prepareVideoSendRecv(id: connection.id)
            if let localVideoTrack = updatedConnection.localVideoTrack,
               let pendingPreview = pendingLocalVideoRenderersByConnectionId.removeValue(forKey: connection.id.normalizedConnectionId) {
                logger.log(level: .info, message: "Attaching buffered local preview renderer now that local video track is available")
                pendingPreview.attach(localVideoTrack)
            }
            // Mirror Apple: attach sender FrameCryptors as soon as track is added (E2EE).
            if enableEncryption && rtcClient.isFrameKeyProviderReady() {
                try await createEncryptedFrame(connection: updatedConnection)
            } else if enableEncryption {
                logger.log(level: .debug, message: "Skipping early video sender cryptor attach until Android key provider is ready")
            }
#endif
            
            // Update connection in manager
            let manager = connectionManager as RTCConnectionManager
            await manager.updateConnection(id: connection.id, with: updatedConnection)
            
            logger.log(level: .info, message: "Successfully added video to stream for connection: \(connection.id)")
            return updatedConnection
        } catch let error as RTCErrors {
            logger.log(level: .error, message: "Failed to add video to stream: \(error.localizedDescription)")
            throw error
        } catch {
            logger.log(level: .error, message: "Unexpected error adding video to stream: \(error)")
            throw RTCErrors.mediaError("Failed to add video to stream: \(error.localizedDescription)")
        }
    }
    
    /// Ensures the peer-connection notifications task is running.
    ///
    /// The session consumes an internal notification stream (emitted by platform delegates) to
    /// coordinate negotiation, media events, and crypto lifecycle changes.
    func handleNotificationsStream() {
        // An existing task is the consumer, even before it reaches the actor. Never cancel it to
        // restart: cancelling an `AsyncStream` iterator finishes the shared stream for every
        // consumer. Teardown and the consumer's own exit clear `notificationsTask`.
        guard notificationsTask == nil else { return }

        notificationsTaskGeneration &+= 1
        let generation = notificationsTaskGeneration
        logger.log(level: .info, message: "Starting peer-notifications consumer task (generation=\(generation))")

        // Use a detached task so this long-lived consumer does not inherit cancellation from
        // whatever call/setup task happened to create it.
        notificationsTask = Task.detached { [weak self] in
            guard let self else { return }
            await self.handlePeerConnectionNotifications(generation: generation)
            // Always clear the task reference when the consumer exits (usually due to
            // cancellation during teardown). Do not use a nested Task here because it can
            // inherit cancellation and fail to run, leaving a completed 'zombie' task.
            await self.notificationsTaskDidFinish(generation: generation)
        }
    }

    private func notificationsTaskDidFinish(generation: UInt64) {
        // Only clear if this is still the latest task.
        guard generation == notificationsTaskGeneration else { return }
        notificationsTask = nil
    }
    
    /// Creates a state stream for a call.
    ///
    /// This initializes the call state machine stream(s) and starts the background task that reacts
    /// to state changes.
    /// - Parameters:
    ///   - call: The call to create a state stream for
    ///   - recipientName: The name/identifier of the recipient (used for SessionIdentity)
    public func createStateStream(with call: Call) async throws {
        // Treat this call's connection id as the active one.
        // This prevents late callbacks from a previous call from affecting the new call.
        activeConnectionId = call.sharedCommunicationId.normalizedConnectionId
        // Retire any previous state consumer while it is still blocked on the old streams.
        // Replacing the streams first would let the old consumer end "naturally" and race
        // its cancellation, so it could observe transitions meant for the new call.
        stateTaskGeneration &+= 1
        stateTask?.cancel()
        stateTask = nil
        await callState.createStreams(with: call)
        handleStateStream()
        // SFU group bootstrap often creates the `RTCPeerConnection` before the app calls
        // `createStateStream`. In that case `createPeerConnection` already ran
        // `setConnectingIfReady` while `CallStateMachine.currentState` was still `nil`, so
        // the transition was skipped. Once we are `.ready`, retry if a connection exists.
        if await hasConnection(id: call.sharedCommunicationId) {
            let callDirection = await callState.callDirection ?? inferredCallDirection(for: call)
            await setConnectingIfReady(call: call, callDirection: callDirection)
        }
    }
    
    /// Returns the dedicated app-layer state stream for database persistence
    /// and CallKit synchronization. Returns `nil` if streams have not been created yet.
    public func appStateStream() async -> AsyncStream<CallStateMachine.State>? {
        await callState.appLayerStream
    }
    
    private func handleStateStream() {
        stateTaskGeneration &+= 1
        let generation = stateTaskGeneration
        stateTask?.cancel()
        stateTask = Task { [weak self] in
            guard let self else { return }
            defer {
                Task { await self.clearStateTaskIfOwned(by: generation) }
            }
            do {
                try Task.checkCancellation()
                guard let stateStream = await self.callState.currentCallStream.first else { return }
                try await self.handleState(stateStream: stateStream)
            } catch is CancellationError {
                return
            } catch {
                self.logger.log(level: .error, message: "State stream handler failed: \(error)")
            }
        }
    }

    private func clearStateTaskIfOwned(by generation: UInt64) {
        guard stateTaskGeneration == generation else { return }
        stateTask = nil
    }
    
    /// Transitions the call state machine to `.connecting` if the session is currently `.ready`.
    ///
    /// This is a convenience guard to avoid invalid transitions when call setup is triggered from
    /// multiple asynchronous entry points.
    ///
    /// - Parameters:
    ///   - call: The call being connected.
    ///   - callDirection: The direction of the call (incoming/outgoing).
    public func setConnectingIfReady(
        call: Call,
        callDirection: CallStateMachine.CallDirection) async {
            switch await callState.currentState {
            case .ready:
                await self.callState.transition(
                    to: .connecting(
                        callDirection,
                        call
                    )
                )
            default:
                logger.log(level: .info, message: "Could not transition to connecting state from current state: \(String(describing: await callState.currentState))")
            }
        }
    
    /// Safely ends a connection with proper cleanup and error handling
    /// - Parameter currentCall: The call to end
    public func finishEndConnection(currentCall: Call?) async {
        await finishEndConnection(currentCall: currentCall, force: false)
    }

    /// Safely ends a connection with proper cleanup and error handling.
    ///
    /// - Parameters:
    ///   - currentCall: The call to end.
    ///   - force: If `true`, performs cleanup even if the session has already recorded teardown
    ///     for this call key. This is used by `shutdown(with:)` to guarantee a full reset.
    public func finishEndConnection(
        currentCall: Call?,
        force: Bool,
        endState: CallStateMachine.EndState = .userInitiated
    ) async {
        let callKey = currentCall.map { teardownKey(for: $0) }
        let connectionIdKey = currentCall?.sharedCommunicationId.trimmingCharacters(in: .whitespacesAndNewlines)
        clearFallbackState(connectionId: connectionIdKey)
        cancelDisconnectGraceTask()

        if let connectionIdKey, !connectionIdKey.isEmpty {
            if !force {
                if !beginEnding(connectionId: connectionIdKey) {
                    logger.log(level: .debug, message: "Skipping duplicate finishEndConnection for connectionId: \(connectionIdKey)")
                    return
                }
            } else {
                // Shutdown uses force so a prior end still resets. Still publish finishing
                // so in-flight Android attach cannot query a disposing PeerConnection.
                _ = beginEnding(connectionId: connectionIdKey)
            }
        } else if let callKey {
            if !force {
                if !beginEnding(callKey: callKey) {
                    logger.log(level: .debug, message: "Skipping duplicate finishEndConnection for callKey: \(callKey)")
                    return
                }
            } else {
                _ = beginEnding(callKey: callKey)
            }
        }

        defer {
            if let connectionIdKey, !connectionIdKey.isEmpty {
                endEnding(connectionId: connectionIdKey)
            }
            if let callKey {
                endEnding(callKey: callKey)
            }
        }

        logger.log(level: .info, message: "Finishing connection for call: \(String(describing: currentCall?.id))")

        // If we're ending the currently active call, clear the active connection marker.
        if let currentCall {
            if activeConnectionId == currentCall.sharedCommunicationId.normalizedConnectionId {
                activeConnectionId = nil
            }
        } else {
            activeConnectionId = nil
        }
        
        let connectionId = currentCall?.sharedCommunicationId.normalizedConnectionId

        if let connectionId, let callForTeardown = currentCall {
            readyForCandidatesByConnectionId[connectionId] = nil
            iceDequeByConnectionId.removeValue(forKey: connectionId)
            iceConnectedOrCompletedConnectionIds.remove(connectionId)
            cancelBufferedCandidateDrain(connectionId: connectionId)
            await taskProcessor.removeJobs(forConnectionId: connectionId)
            for key in sfuRoomSignalingPropsKeys(
                roomId: callForTeardown.sharedCommunicationId,
                sfuRecipientId: callForTeardown.resolvedChannelWireId ?? callForTeardown.sharedCommunicationId,
                resolvedWireId: callForTeardown.channelWireId) {
                sfuRoomSignalingPropsByConnectionId.removeValue(forKey: key)
            }
#if canImport(WebRTC)
            stopInboundVideoFlowProbe(connectionId: connectionId)
            stopOutboundVideoFlowProbe(connectionId: connectionId)
#endif
            initialSfuGroupMediaOfferSentConnectionIds.remove(teardownConnectionIdKey(callForTeardown.sharedCommunicationId))
            oneToOneSfuReceiveKeyReadyConnectionIds.remove(teardownConnectionIdKey(callForTeardown.sharedCommunicationId))
            oneToOneSfuPostCipherHandshakeSentConnectionIds.remove(teardownConnectionIdKey(callForTeardown.sharedCommunicationId))
            remoteVideoRendererAttachedTrackIdByConnectionId.removeValue(forKey: connectionId)
            iceHadMediaPathDisruptionByConnectionId.removeValue(forKey: connectionId)
            clearRemoteParticipantVideoRendererAttachments(connectionId: connectionId)
            sfuRenegotiationReceiverCryptorRebindDeferredConnectionIds.remove(teardownConnectionIdKey(callForTeardown.sharedCommunicationId))
            pendingRemoteVideoRenderersByConnectionId.removeValue(forKey: connectionId)
#if os(iOS) || os(macOS)
            if let previewRenderer = localPreviewCaptureRenderersByConnectionId.removeValue(forKey: connectionId) {
                // Stop injecting camera frames into WebRTC before the senders are destroyed below;
                // in-flight frames on the `video_frame_transformer` queue can otherwise deadlock
                // teardown (see drainAppleSenderFrameTransformersBeforeSenderTeardown).
                await previewRenderer.setCapture(nil)
            }
#endif
#if os(Android)
            pendingLocalVideoRenderersByConnectionId.removeValue(forKey: connectionId)
#endif
        }
        
        // Clean up video and crypto resources before closing connection
        if let connectionId,
           var connection = await connectionManager.findConnection(with: connectionId) {
#if canImport(WebRTC)
            // Stop adaptive video sender control for this connection.
            stopAdaptiveVideoSend(connectionId: connectionId)

            // Disable video tracks first to stop capture/rendering
            if connection.localVideoTrack != nil {
                await setVideoTrack(isEnabled: false, connectionId: connectionId)
                logger.log(level: .debug, message: "Disabled local video track for connection: \(connectionId)")
            }
            
            // Clean up video capture wrapper - this stops the capture
            if connection.rtcVideoCaptureWrapper != nil {
                connection.rtcVideoCaptureWrapper = nil
                logger.log(level: .debug, message: "Cleaned up video capture wrapper for connection: \(connectionId)")
            }
            
            // Disable and release FrameCryptor instances for this connection
            connection.videoFrameCryptor?.enabled = false
            connection.videoFrameCryptor?.delegate = nil
            connection.videoSenderCryptor?.enabled = false
            connection.videoSenderCryptor?.delegate = nil
            connection.audioFrameCryptor?.enabled = false
            connection.audioFrameCryptor?.delegate = nil
            connection.audioSenderCryptor?.enabled = false
            connection.audioSenderCryptor?.delegate = nil
            
            connection.videoFrameCryptor = nil
            connection.videoSenderCryptor = nil
            connection.audioFrameCryptor = nil
            connection.audioSenderCryptor = nil
            for (_, cryptor) in connection.videoReceiverCryptorsByParticipantId {
                cryptor.enabled = false
                cryptor.delegate = nil
            }
            connection.videoReceiverCryptorsByParticipantId.removeAll()
            connection.videoReceiverCryptorBindingsByParticipantId.removeAll()
            for (_, cryptor) in connection.audioReceiverCryptorsByParticipantId {
                cryptor.enabled = false
                cryptor.delegate = nil
            }
            connection.audioReceiverCryptorsByParticipantId.removeAll()
            connection.audioReceiverCryptorBindingsByParticipantId.removeAll()
            
            // Clean up screen share resources
            connection.screenSenderCryptor?.enabled = false
            connection.screenSenderCryptor?.delegate = nil
            connection.screenSenderCryptor = nil
            connection.screenSenderCryptorBinding = nil
            for (_, cryptor) in connection.screenReceiverCryptorsByParticipantId {
                cryptor.enabled = false
                cryptor.delegate = nil
            }
            connection.screenReceiverCryptorsByParticipantId.removeAll()
            connection.screenReceiverCryptorBindingsByParticipantId.removeAll()
            if connection.localScreenTrack != nil, let captureSource = screenCaptureSourceForCurrentPlatform {
                await stopPlatformScreenCapture(captureSource)
            }
            // Capture injection is unbound and sender cryptors are disabled above; let encrypted
            // frames already in flight drain before `cleanup` closes the peer connection and
            // destroys the RTP senders.
            await drainAppleSenderFrameTransformersBeforeSenderTeardown()
            let hadLocalScreenTrack = connection.localScreenTrack != nil
            connection.localScreenTrack = nil
            connection.screenCaptureWrapper = nil
            if hadLocalScreenTrack {
                notifyLocalScreenShareChanged(isSharing: false)
            }
            for participantId in connection.remoteScreenTracksByParticipantId.keys {
                notifyRemoteScreenTrackChanged(
                    RemoteScreenTrackEvent(connectionId: connection.id, participantId: participantId, isActive: false)
                )
            }
            connection.remoteScreenTracksByParticipantId.removeAll()

            for participantId in connection.remoteVideoTracksByParticipantId.keys {
                notifyRemoteParticipantTrackChanged(
                    RemoteParticipantTrackEvent(connectionId: connection.id, participantId: participantId, kind: "video", isActive: false)
                )
            }
            connection.remoteVideoTracksByParticipantId.removeAll()
            connection.remoteAudioTracksByParticipantId.removeAll()
            
            // Clear video track references
            connection.localVideoTrack = nil
            connection.remoteVideoTrack = nil
            connection.auxiliaryRemoteVideoRenderers.removeAll()
            connection.localAudioTrack = nil
            
            await connectionManager.updateConnection(id: connectionId, with: connection)
            logger.log(level: .debug, message: "Cleaned up video and crypto resources for connection: \(connectionId)")
#elseif os(Android)
            // Stop adaptive video sender control for this connection.
            stopAdaptiveVideoSend(connectionId: connectionId)
            // Android cleanup resets the shared rtcClient for reuse, but ensure video is disabled.
            await setVideoTrack(isEnabled: false, connectionId: connectionId)

            // Stop local screen capture
            let hadLocalScreenTrack = connection.localScreenTrack != nil
            rtcClient.stopScreenCapture()
            connection.localScreenTrack = nil
            if hadLocalScreenTrack {
                notifyLocalScreenShareChanged(isSharing: false)
            }

            // Emit removal events for any active remote screen shares (per-participant and legacy single)
            for participantId in connection.remoteScreenTracksByParticipantId.keys {
                notifyRemoteScreenTrackChanged(
                    RemoteScreenTrackEvent(connectionId: connection.id, participantId: participantId, isActive: false)
                )
            }
            connection.remoteScreenTracksByParticipantId.removeAll()
            if connection.remoteScreenTrack != nil {
                let resolvedParticipant = connection.remoteParticipantId.isEmpty ? connection.id : connection.remoteParticipantId
                notifyRemoteScreenTrackChanged(
                    RemoteScreenTrackEvent(connectionId: connection.id, participantId: resolvedParticipant, isActive: false)
                )
                connection.remoteScreenTrack = nil
            }

            // Emit removal events for per-participant video tracks
            for participantId in connection.remoteVideoTracksByParticipantId.keys {
                notifyRemoteParticipantTrackChanged(
                    RemoteParticipantTrackEvent(connectionId: connection.id, participantId: participantId, kind: "video", isActive: false)
                )
            }
            connection.remoteVideoTracksByParticipantId.removeAll()
            connection.remoteVideoTrack = nil
            connection.remoteAudioTracksByParticipantId.removeAll()
            connection.androidRemoteAudioResolvedTrackIdsByParticipantId.removeAll()
            clearAndroidSessionRemoteAudioResolvedTrackIdsForNewCall()

            await connectionManager.updateConnection(id: connectionId, with: connection)
#endif
        }

        // Remove per-connection identities and any pending ciphertext so the next call
        // starts with a fresh crypto state. This is platform independent.
        if let connectionId {
            await keyManager.removeConnectionIdentity(connectionId: connectionId)
            await pcKeyManager.removeConnectionIdentity(connectionId: connectionId)
        }
        
        func cleanup(connection: RTCConnection) async {
#if os(Android)
            self.rtcClient.resetPeerConnectionForRetry(connection.peerConnection)
            logger.log(level: .info, message: "Did reset AndroidRTCClient for call: \(connection)")
#else
            connection.peerConnection.delegate = nil
            connection.peerConnection.close()
#endif
        }

        // Close peer connection(s).
        //
        // Important: do NOT close an arbitrary "last connection" when the call-specific connection
        // can't be found. Late callbacks from a previous call can arrive after a new call has
        // already created its peer connection; closing the wrong connection breaks subsequent calls.
        if let currentCall {
            if let connection = await connectionManager.findConnection(with: currentCall.sharedCommunicationId) {
                await cleanup(connection: connection)
                logger.log(level: .debug, message: "Closed peer connection for call: \(currentCall.sharedCommunicationId)")
            } else {
                let activeIds = await connectionManager.findAllConnections().map { $0.id }
                logger.log(
                    level: .warning,
                    message: "No peer connection found to close for call: \(String(describing: currentCall.sharedCommunicationId)); activeConnections=\(activeIds)"
                )
            }
        } else {
            let remainingConnections = await connectionManager.findAllConnections()
            for connection in remainingConnections {
#if canImport(WebRTC)
                stopInboundVideoFlowProbe(connectionId: connection.id)
                stopOutboundVideoFlowProbe(connectionId: connection.id)
#endif
                await cleanup(connection: connection)
                // Remove per-connection identity so the next call starts clean.
                await keyManager.removeConnectionIdentity(connectionId: connection.id)
            }

            // Remove all connections from the manager so subsequent calls don't accidentally
            // reference stale connections.
            await connectionManager.removeAllConnections()

            // Clear any buffered renderer requests since they are scoped to old connections.
            pendingRemoteVideoRenderersByConnectionId.removeAll()
#if os(iOS) || os(macOS)
            localPreviewCaptureRenderersByConnectionId.removeAll()
#endif
#if os(Android)
            pendingLocalVideoRenderersByConnectionId.removeAll()
#endif

            if !remainingConnections.isEmpty {
                logger.log(level: .debug, message: "Closed \(remainingConnections.count) peer connection(s) (no call provided)")
            }
        }
        
        if let currentCall {
            // Remove connection from manager
            await connectionManager.removeConnection(with: currentCall.sharedCommunicationId)
        }
        
        await emitTerminalEndedStateIfNeeded(for: currentCall, endState: endState)

        // Reset call state
        await self.callState.resetState()

        // Reset inbound call answer gating
        resetCallAnswerGating()
        
        // Reset connection state
        pcState = PeerConnectionState.none
        pcStateByConnectionId.removeAll()
        cancelAllBufferedCandidateDrains()
        readyForCandidatesByConnectionId.removeAll()
        iceConnectedOrCompletedConnectionIds.removeAll()
        for task in inboundVideoFlowSamplerTasksByConnectionId.values {
            task.cancel()
        }
        inboundVideoFlowSamplerTasksByConnectionId.removeAll()
        inboundVideoFlowSamplerActiveByConnectionId.removeAll()
        inboundVideoFlowSamplerGenerationByConnectionId.removeAll()
        unansweredGroupMediaReadyResentKeys.removeAll()
        confirmedSfuGroupMediaReadyKeys.removeAll()
        pendingSfuGroupMediaReadyKeys.removeAll()
        essentialOutboundInFlightCountByConnectionId.removeAll()
        e2eeSenderFailedConnectionIds.removeAll()
        requiresExternalAudioActivation = false
        externalAudioActivationOpen = false
        pendingCallCipherPeerConnectionBootstrapByConnectionId.removeAll()
#if os(Android)
        lastInboundVideoCountersByConnectionId.removeAll()
#endif
#if canImport(WebRTC)
        for task in inboundVideoFlowProbeTasksByConnectionId.values {
            task.cancel()
        }
        inboundVideoFlowProbeTasksByConnectionId.removeAll()
        cachedInboundVideoFlowByConnectionId.removeAll()
        lastInboundVideoCountersByConnectionId.removeAll()
        for task in outboundVideoFlowProbeTasksByConnectionId.values {
            task.cancel()
        }
        outboundVideoFlowProbeTasksByConnectionId.removeAll()
        lastOutboundVideoCountersByConnectionId.removeAll()
        lastOutboundVideoRecoveryUptimeNsByConnectionId.removeAll()
#endif

        // Clear any queued outbound candidates.
        iceDequeByConnectionId.removeAll()
        inboundCallCiphertextsInFlight.removeAll()
        processedInboundCallCiphertexts.removeAll()
        senderFrameKeyProvisioningConnectionIds.removeAll()
        senderFrameKeyProvisionedConnectionIds.removeAll()
        senderFrameKeyIdentityFingerprintByConnectionId.removeAll()
        oneToOneSfuReceiveKeyReadyConnectionIds.removeAll()
        oneToOneSfuPostCipherHandshakeSentConnectionIds.removeAll()
        remoteVideoRendererAttachedTrackIdByConnectionId.removeAll()
        remoteParticipantVideoRendererAttachedTrackIdByKey.removeAll()
        sfuRenegotiationReceiverCryptorRebindDeferredConnectionIds.removeAll()
        sfuRenegotiationInFlightConnectionIds.removeAll()
        oneToOneSfuLockedRemoteDeviceIdByNormalizedConnectionId.removeAll()
        lastFrameKeyIndexByParticipantId.removeAll()
        lastSharedFrameKeyIndex = 0
        clearAndroidSessionRemoteAudioResolvedTrackIdsForNewCall()
#if canImport(WebRTC) && !os(Android)
        keyProvider = nil
#endif
#if os(Android)
        rtcClient.resetFrameKeyProviderForHangup()
#endif
        
        // Clean up candidate buffers
        for (_, consumer) in inboundCandidateConsumers {
            await consumer.removeAll()
        }
        inboundCandidateConsumers.removeAll()
        
        // Clear any buffered media toggles.
        pendingVideoEnabledByConnectionId.removeAll()
        pendingAudioEnabledByConnectionId.removeAll()
        
        pendingDeferredSfuRenegotiationOffers.removeAll()
        signalingStateByConnectionId.removeAll()
        for group in groupCalls.values {
            await group.leave()
        }
        groupCalls.removeAll()
        mediaDelegate = nil

        // Reset counters and flags
        notRunning = true
        isGroupCall = false
        lastId = 0
        iceId = 0
        
        logger.log(level: .info, message: "Successfully finished connection for call: \(String(describing: currentCall?.id))")
    }

    private func emitTerminalEndedStateIfNeeded(
        for call: Call?,
        endState: CallStateMachine.EndState
    ) async {
        guard let call else { return }
        switch await callState.currentState {
        case .ended, .failed, .callAnsweredAuxDevice:
            return
        default:
            await callState.transition(to: .ended(endState, call))
        }
    }
    
    /// Returns `true` if the connection manager currently contains a connection with `id`.
    public func hasConnection(id: String) async -> Bool {
        await connectionManager.findConnection(with: id) != nil
    }
}
