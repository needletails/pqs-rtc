//
//  AndroidPeerConnectionDelegate.swift
//  pqs-rtc
//
//  Created by Cole M on 10/4/25.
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

#if os(Android) || DEBUG // DEBUG: so the tests run on the Mac
import Foundation
import NeedleTailLogger
import Synchronization

/// Turns one connection's reports into the session's notifications.
final class AndroidPeerConnectionDelegate: EnginePeerConnectionDelegate {
    private struct State {
        weak var client: AndroidRTCClient?
        var isShutdown = false
    }

    private let logger: NeedleTailLogger
    private let continuation: AsyncStream<PeerConnectionNotifications?>.Continuation
    private let connectionId: String
    private let state = Mutex(State())

    init(
        connectionId: String,
        logger: NeedleTailLogger,
        continuation: AsyncStream<PeerConnectionNotifications?>.Continuation
    ) {
        self.connectionId = connectionId
        self.logger = logger
        self.continuation = continuation
    }

    func setRTCClient(_ client: AndroidRTCClient) {
        state.withLock { $0.client = client }
    }

    func shutdown() async {
        state.withLock {
            $0.isShutdown = true
            $0.client = nil
        }
    }

    private func notify(_ message: @autoclosure () -> String, level: Level = .info, _ notification: PeerConnectionNotifications) {
        guard !state.withLock({ $0.isShutdown }), !connectionId.isEmpty else { return }
        logger.log(level: level, message: "\(message()) connection=\(connectionId)")
        continuation.yield(notification)
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didChange stateChanged: EngineSignalingState) {
        notify("Signaling state changed to: \(stateChanged)", .signalingStateDidChange(connectionId, stateChanged))
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didChange newState: EngineIceGatheringState) {
        notify("ICE gathering state changed to: \(newState)", .iceGatheringDidChange(connectionId, newState))
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didChange newState: EngineIceConnectionState) {
        notify("ICE connection state changed to: \(newState)", .iceConnectionStateDidChange(connectionId, newState))
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didChangeStandardizedIceConnectionState newState: EngineIceConnectionState) {
        notify("Standardized ICE connection state changed to: \(newState)", .standardizedIceConnectionState(connectionId, newState))
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didGenerate candidate: EngineIceCandidate) {
        notify("ICE candidate generated", level: .debug,
               .generatedIceCandidate(connectionId, candidate.sdp, candidate.sdpMLineIndex, candidate.sdpMid))
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didStartReceivingOn transceiver: EngineMediaTransceiver) {
        // Before the session hears of it, which may bind its cryptor much later.
        if transceiver.mediaType == .audio {
            state.withLock { $0.client }?.holdRemoteAudioUntilCryptorAttached(transceiver.receiver)
        }
        let kind = transceiver.receiver.track?.kind ?? "unknown"
        notify("Started receiving: \(kind)", .startedReceiving(connectionId, kind))
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didAdd rtpReceiver: EngineMediaReceiver, streams: [EngineMediaStream]) {
        guard let track = rtpReceiver.track else { return }
        let streamIds = streams.map(\.streamId)
        notify("Receiver added kind=\(track.kind) trackId=\(track.trackId) streams=\(streamIds)",
               .didAddReceiver(connectionId, track.kind, streamIds, track.trackId))
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didRemove rtpReceiver: EngineMediaReceiver) {
        let kind = rtpReceiver.track?.kind ?? "unknown"
        notify("Receiver removed: \(kind)", .startedReceiving(connectionId, "removed_\(kind)"))
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didAdd stream: EngineMediaStream) {
        notify("Stream added: \(stream.streamId)", .addedStream(connectionId, stream.streamId))
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didRemove stream: EngineMediaStream) {
        notify("Stream removed: \(stream.streamId)", .removedStream(connectionId, stream.streamId))
    }

    func peerConnectionShouldNegotiate(_ peerConnection: EnginePeerConnection) {
        notify("Device changed network; PeerConnection should negotiate", .shouldNegotiate(connectionId))
    }
}
#endif
