//
//  ApplePeerConnectionDelegate.swift
//  pqs-rtc
//
//  Created by Cole M on 10/4/25.
//
import Foundation
import NeedleTailLogger

#if !os(Android)
/// A WebRTC delegate bridge for Apple platforms.
///
/// `ApplePeerConnectionDelegate` adapts WebRTC delegate callbacks into
/// `PeerConnectionNotifications` events, which are yielded into the session's notification stream.
final class ApplePeerConnectionDelegate: NSObject, EnginePeerConnectionDelegate, @unchecked Sendable {
    
    private let connectionId: String
    private let lock = NSLock()
    private let logger: NeedleTailLogger
    private let continuation: AsyncStream<PeerConnectionNotifications?>.Continuation
    private var isShutdown = false
    
    init(
        connectionId: String,
        logger: NeedleTailLogger,
        continuation: AsyncStream<PeerConnectionNotifications?>.Continuation
    ) {
        self.connectionId = connectionId
        self.logger = logger
        self.continuation = continuation
    }
    
    /// Stops the notification stream for this delegate.
    ///
    /// This should be invoked during connection/session teardown.
    func shutdown() async {
        lock.withLock { [weak self] in
            guard let self else { return }
            isShutdown = true
        }
    }
    
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange newState: EngineIceGatheringState) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            self.logger.log(level: .info, message: "ICE gathering state changed to: \(newState.description)")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.iceGatheringDidChange(self.connectionId, newState))
        }
    }
    
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange stateChanged: EngineSignalingState) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            self.logger.log(level: .info, message: "Signaling state changed to: \(stateChanged.description)")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.signalingStateDidChange(self.connectionId, stateChanged))
        }
    }
    
    func peerConnection(_ peerConnection: EnginePeerConnection, didAdd stream: EngineMediaStream) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            self.logger.log(level: .info, message: "Stream added: \(stream.streamId)")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.addedStream(self.connectionId, stream.streamId))
        }
    }

    // Unified Plan: invoked when a new remote receiver/track is added.
    func peerConnection(_ peerConnection: EnginePeerConnection, didAdd rtpReceiver: EngineMediaReceiver, streams: [EngineMediaStream]) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            let kind = rtpReceiver.track?.kind ?? "unknown"
            let trackId = rtpReceiver.track?.trackId ?? ""
            let streamIds = streams.map { $0.streamId }
            self.logger.log(level: .info, message: "Receiver added connection=\(self.connectionId) kind=\(kind) trackId=\(trackId) streams=\(streamIds) pc=\(EnginePeerConnectionMediaDiagnostics.summary(peerConnection))")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.didAddReceiver(self.connectionId, kind, streamIds, trackId))
        }
    }
    
    func peerConnection(_ peerConnection: EnginePeerConnection, didRemove stream: EngineMediaStream) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            self.logger.log(level: .info, message: "Stream removed: \(stream.streamId)")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.removedStream(self.connectionId, stream.streamId))
        }
    }
    
    func peerConnectionShouldNegotiate(_ peerConnection: EnginePeerConnection) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            self.logger.log(level: .info, message: "Device changed network; PeerConnection should negotiate")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.shouldNegotiate(self.connectionId))
        }
    }
    
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange newState: EngineIceConnectionState) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            self.logger.log(level: .info, message: "ICE connection state changed to: \(newState.description)")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.iceConnectionStateDidChange(self.connectionId, newState))
        }
    }
    
    func peerConnection(_ peerConnection: EnginePeerConnection, didGenerate candidate: EngineIceCandidate) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            self.logger.log(level: .debug, message: "ICE candidate generated: \(candidate.sdp)")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.generatedIceCandidate(self.connectionId, candidate.sdp, candidate.sdpMLineIndex, candidate.sdpMid))
        }
    }
    
    func peerConnection(_ peerConnection: EnginePeerConnection, didChangeStandardizedIceConnectionState newState: EngineIceConnectionState) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            self.logger.log(level: .info, message: "Standardized ICE connection state changed to: \(newState.description)")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.standardizedIceConnectionState(self.connectionId, newState))
        }
    }
    
    func peerConnection(_ peerConnection: EnginePeerConnection, didRemove candidates: [EngineIceCandidate]) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            self.logger.log(level: .info, message: "Removed \(candidates.count) ICE candidates")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.removedIceCandidates(self.connectionId, candidates.count))
        }
    }
    
    func peerConnection(_ peerConnection: EnginePeerConnection, didStartReceivingOn transceiver: EngineMediaTransceiver) {
        lock.withLock { [weak self] in
            guard let self else { return }
            guard !self.isShutdown else { return }
            let trackKind = transceiver.receiver.track?.kind ?? "unknown"
            let trackId = transceiver.receiver.track?.trackId ?? "nil"
            self.logger.log(level: .info, message: "Started receiving on transceiver connection=\(self.connectionId) kind=\(trackKind) trackId=\(trackId) pc=\(EnginePeerConnectionMediaDiagnostics.summary(peerConnection))")
            guard !self.connectionId.isEmpty else { return }
            self.continuation.yield(.startedReceiving(self.connectionId, trackKind))
        }
    }
}
#endif
