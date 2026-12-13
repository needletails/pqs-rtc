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
public final class AndroidPeerConnectionDelegate: RTCPeerConnectionDelegate {
    private struct State {
        weak var client: AndroidRTCClient?
        var isShutdown = false
    }

    private let logger: NeedleTailLogger
    private let continuation: AsyncStream<PeerConnectionNotifications?>.Continuation
    private let connectionId: String
    private let state = Mutex(State())

    public init(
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

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        let new = SPTSignalingState(state: stateChanged)
        notify("Signaling state changed to: \(new)", .signalingStateDidChange(connectionId, new))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        let new = SPTIceGatheringState(state: newState)
        notify("ICE gathering state changed to: \(new)", .iceGatheringDidChange(connectionId, new))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        let new = SPTIceConnectionState(state: newState)
        notify("ICE connection state changed to: \(new)", .iceConnectionStateDidChange(connectionId, new))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChangeStandardizedIceConnectionState newState: RTCIceConnectionState) {
        let new = SPTIceConnectionState(state: newState)
        notify("Standardized ICE connection state changed to: \(new)", .standardizedIceConnectionState(connectionId, new))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        notify("ICE candidate generated", level: .debug,
               .generatedIceCandidate(connectionId, candidate.sdp, candidate.sdpMLineIndex, candidate.sdpMid))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {
        // Before the session hears of it, which may bind its cryptor much later.
        if transceiver.mediaType == .audio {
            state.withLock { $0.client }?.holdRemoteAudioUntilCryptorAttached(transceiver.receiver)
        }
        let kind = transceiver.receiver.track?.kind ?? "unknown"
        notify("Started receiving: \(kind)", .startedReceiving(connectionId, kind))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        guard let track = rtpReceiver.track else { return }
        let streamIds = streams.map(\.streamId)
        notify("Receiver added kind=\(track.kind) trackId=\(track.trackId) streams=\(streamIds)",
               .didAddReceiver(connectionId, track.kind, streamIds, track.trackId))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove rtpReceiver: RTCRtpReceiver) {
        let kind = rtpReceiver.track?.kind ?? "unknown"
        notify("Receiver removed: \(kind)", .startedReceiving(connectionId, "removed_\(kind)"))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        notify("Stream added: \(stream.streamId)", .addedStream(connectionId, stream.streamId))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {
        notify("Stream removed: \(stream.streamId)", .removedStream(connectionId, stream.streamId))
    }

    public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {
        notify("Device changed network; PeerConnection should negotiate", .shouldNegotiate(connectionId))
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        notify("Data channel opened: \(dataChannel.label)", .dataChannel(connectionId, dataChannel.label))
    }
}
#endif
