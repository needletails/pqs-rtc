//
//  AndroidRTCClient.swift
//  pqs-rtc
//
//  Copyright (c) 2026 NeedleTails Organization.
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
import Synchronization

public enum RTCClientErrors: Error, Sendable {
    case peerConnectionError(String)
}

/// What a connection received on its video receivers, in all.
public struct AndroidInboundVideoCounters: Sendable {
    public let packetsReceived: Int64
    public let framesDecoded: Int64

    public init(packetsReceived: Int64, framesDecoded: Int64) {
        self.packetsReceived = packetsReceived
        self.framesDecoded = framesDecoded
    }
}

struct AndroidAdaptiveNetworkStats: Sendable {
    var availableOutgoingBitrateBps: Double?
    /// Nil: SwiftRTC does not estimate it.
    var availableIncomingBitrateBps: Double?
    var currentRttSeconds: Double?
    var inboundVideoPacketsReceived: Int64 = 0
    var inboundVideoPacketsLost: Int64 = 0
}

/// The device's camera and screen. Starting one returns at once, and a start that a stop
/// overtakes comes to nothing.
protocol AndroidCapture: Sendable {
    func startCamera(useFrontCamera: Bool, into source: RTCVideoSource)
    func stopCamera()
    func startScreen(width: Int, height: Int, fps: Int, into source: RTCVideoSource)
    func stopScreen()
}

/// The Android call: one connection at a time, this side's tracks on it, its frame cryptors
/// and the camera and screen that feed it. Keys and handlers outlive the connection.
final class AndroidRTCClient: Sendable {
    private struct LocalVideo {
        let source: RTCVideoSource
        let track: RTCVideoTrack
    }

    private struct State {
        var connection: RTCPeerConnection?
        /// The connection's call is ending: no tracks are looked up on it any more.
        var isRetired = false
        var audio: RTCAudioTrack?
        var camera: LocalVideo?
        var screen: LocalVideo?
        var cryptors: AndroidFrameCryptors
    }

    private let capture: any AndroidCapture
    private let factory = RTCPeerConnectionFactory()
    private let handlers = AndroidFrameCryptorHandlers()
    private let state: Mutex<State>

    init(capture: any AndroidCapture) {
        self.capture = capture
        state = Mutex(State(cryptors: AndroidFrameCryptors(handlers: handlers)))
    }

    // MARK: - Connection

    /// Makes the connection of a new call or a new attempt, which takes the place of the one
    /// before. A call whose own teardown has not run yet may still have left one here, and
    /// its cryptors: the new senders would go without.
    func makeConnection(with configuration: RTCConfiguration, delegate: AndroidPeerConnectionDelegate?) throws -> RTCPeerConnection {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let new = factory.peerConnection(with: configuration, constraints: constraints, delegate: delegate) else {
            throw RTCClientErrors.peerConnectionError("Failed to create PeerConnection")
        }
        let old = state.withLock { state in
            defer { state.connection = new }
            state.isRetired = false
            if state.connection != nil { state.cryptors.disposeAll() }
            return state.connection
        }
        close(old)
        return new
    }

    /// Closes the connection and drops this side's tracks, so that another attempt or call
    /// can start here. The keys stay: a new attempt in the same call needs them.
    ///
    /// `target` is the connection a call's own teardown ends. When a newer one has taken its
    /// place, nothing happens. Nil ends the current one.
    func resetPeerConnectionForRetry(_ target: RTCPeerConnection? = nil) {
        let ended: State? = state.withLock { state in
            guard target == nil || target === state.connection else { return nil }
            defer {
                state.cryptors.disposeAll()
                state = State(cryptors: state.cryptors)
            }
            return state
        }
        guard let ended else { return }
        capture.stopCamera()
        capture.stopScreen()
        close(ended.connection)
        for track in [ended.audio, ended.camera?.track, ended.screen?.track] { track?.end() }
    }

    /// Its last states are nobody's business any more: the delegate goes first.
    private func close(_ connection: RTCPeerConnection?) {
        connection?.delegate = nil
        connection?.close()
    }

    /// Stops track lookups on the connection of a call that is ending, or on the current one
    /// when `target` is nil. A newer connection is left alone.
    func retireCurrentNativePeerConnection(_ target: RTCPeerConnection? = nil) {
        state.withLock { state in
            if target == nil || target === state.connection { state.isRetired = true }
        }
    }

    func peerConnectionIsUsableForTrackResolution(_ connection: RTCPeerConnection) -> Bool {
        state.withLock { $0.connection === connection && !$0.isRetired } && connection.signalingState != .closed
    }

    /// True once media can flow: a late relay fallback is then not needed.
    func peerConnectionTransportIsEstablished(_ connection: RTCPeerConnection) -> Bool {
        peerConnectionIsUsableForTrackResolution(connection) && [.connected, .completed].contains(connection.iceConnectionState)
    }

    private func current() throws -> RTCPeerConnection {
        guard let connection = state.withLock({ $0.connection }) else {
            throw RTCClientErrors.peerConnectionError("PeerConnection not yet established")
        }
        return connection
    }

    // MARK: - Negotiation

    func createOffer(constraints: RTCMediaConstraints) async throws -> RTCSessionDescription {
        try await current().offer(for: constraints)
    }

    func createAnswer(constraints: RTCMediaConstraints) async throws -> RTCSessionDescription {
        try await current().answer(for: constraints)
    }

    func setLocalDescription(_ description: RTCSessionDescription) async throws {
        try await current().setLocalDescription(description)
    }

    func setRemoteDescription(_ description: RTCSessionDescription) async throws {
        try await current().setRemoteDescription(description)
    }

    func addIceCandidate(_ candidate: RTCIceCandidate) async throws {
        try await current().add(candidate)
    }

    // MARK: - This side's tracks

    /// Sends the microphone.
    func prepareAudioSendRecv(id: String) throws {
        let connection = try current()
        let track = factory.audioTrack(withTrackId: "audio_\(id)")
        state.withLock { $0.audio = track }
        _ = connection.add(track, streamIds: ["stream_\(id)"])
    }

    /// Sends the camera, whose pictures begin with `startLocalVideoCaptureIfNeeded`.
    func prepareVideoSendRecv(id: String) throws -> RTCVideoTrack {
        let connection = try current()
        let track = state.withLock { state in
            let camera = state.camera ?? makeVideo(factory.videoSource(), trackId: "video_\(id)")
            state.camera = camera
            return camera.track
        }
        if !connection.senders.contains(where: { $0.track === track }) { _ = connection.add(track, streamIds: ["stream_\(id)"]) }
        return track
    }

    private func makeVideo(_ source: RTCVideoSource, trackId: String) -> LocalVideo {
        LocalVideo(source: source, track: factory.videoTrack(with: source, trackId: trackId))
    }

    func setAudioEnabled(_ enabled: Bool) {
        state.withLock { $0.audio }?.isEnabled = enabled
    }

    func setVideoEnabled(_ enabled: Bool) {
        state.withLock { $0.camera }?.track.isEnabled = enabled
    }

    /// Opens the camera, unless it is open or the user has turned it off.
    func startLocalVideoCaptureIfNeeded(useFrontCamera: Bool = true) {
        guard let camera = state.withLock({ $0.camera }), camera.track.isEnabled else { return }
        capture.startCamera(useFrontCamera: useFrontCamera, into: camera.source)
    }

    /// Returns once the camera is closed.
    func stopLocalVideo() { capture.stopCamera() }

    /// What the camera's sender may use. It takes effect at once.
    func setVideoSenderEncodings(maxBitrateBps: Int, maxFramerate: Int, scaleResolutionDownBy: Double) {
        guard let sender = state.withLock({ $0.connection })?.senders.first(where: \.sendsCamera) else { return }
        let parameters = sender.parameters
        for encoding in parameters.encodings {
            encoding.maxBitrateBps = NSNumber(value: maxBitrateBps)
            encoding.maxFramerate = NSNumber(value: maxFramerate)
            encoding.scaleResolutionDownBy = NSNumber(value: scaleResolutionDownBy)
        }
        sender.parameters = parameters
    }

    // MARK: - Screen sharing

    /// Keeps the third section of an SFU call for a screen: sections are audio, camera,
    /// screen, so any second video transceiver is the screen's.
    func reserveScreenShareSlot(streamId: String) throws {
        let connection = try current()
        guard connection.transceivers.count(where: { $0.mediaType == .video }) < 2 else { return }
        let options = RTCRtpTransceiverInit()
        options.direction = .inactive
        options.streamIds = [streamId]
        _ = connection.addTransceiver(of: .video, init: options)
    }

    /// Sends the screen and starts capturing it.
    func prepareScreenShareSendRecv(id: String, width: Int, height: Int, fps: Int) throws -> RTCVideoTrack {
        let connection = try current()
        let screen = state.withLock { state in
            let screen = state.screen ?? makeVideo(factory.screenSource(), trackId: "screen_\(id)")
            state.screen = screen
            return screen
        }
        attachScreen(screen.track, streamId: "screen_\(id)", to: connection)
        capture.startScreen(width: width, height: height, fps: fps, into: screen.source)
        return screen.track
    }

    /// Every share of a call goes on the screen's section, the next one after a stop too.
    /// `add` would open a new section for that one: it never takes a transceiver that has sent.
    private func attachScreen(_ track: RTCVideoTrack, streamId: String, to connection: RTCPeerConnection) {
        guard !connection.senders.contains(where: { $0.track === track }) else { return }
        let free = connection.transceivers.filter { $0.mediaType == .video }.dropFirst().first { $0.sender.track == nil }
        guard let transceiver = free else {
            let options = RTCRtpTransceiverInit()
            options.direction = .sendOnly
            options.streamIds = [streamId]
            _ = connection.addTransceiver(with: track, init: options)
            return
        }
        transceiver.sender.track = track
        transceiver.sender.streamIds = [streamId]
        transceiver.setDirection(RTCRtpTransceiverDirection(sends: true, receives: transceiver.direction.receives))
    }

    /// Stops capturing and takes the screen off its sender, so that the next offer says it
    /// is gone and the section is free for the next share.
    func stopScreenCapture() {
        let (connection, screen) = state.withLock { state in
            defer { state.screen = nil }
            state.cryptors.disposeScreenSender()
            return (state.connection, state.screen)
        }
        capture.stopScreen()
        guard let screen else { return }
        for sender in connection?.senders ?? [] where sender.track === screen.track {
            _ = connection?.removeTrack(sender)
            sender.streamIds = []
        }
        screen.track.end()
    }

    // MARK: - The other side's tracks

    private func receivers(of connection: RTCPeerConnection, _ isWanted: (RTCRtpTransceiver) -> Bool) -> [RTCRtpReceiver] {
        guard peerConnectionIsUsableForTrackResolution(connection) else { return [] }
        return connection.transceivers.filter(isWanted).map(\.receiver)
    }

    private func video(_ connection: RTCPeerConnection, mid: String? = nil, where isWanted: (String) -> Bool) -> RTCVideoTrack? {
        receivers(of: connection) { mid == nil || $0.mid == mid }
            .lazy.compactMap { $0.track as? RTCVideoTrack }
            .first { $0.readyState == .live && isWanted($0.trackId) }
    }

    private func audio(_ connection: RTCPeerConnection, mid: String? = nil, where isWanted: (String) -> Bool) -> RTCAudioTrack? {
        receivers(of: connection) { mid == nil || $0.mid == mid }
            .lazy.compactMap { $0.track as? RTCAudioTrack }
            .first { isWanted($0.trackId) }
    }

    /// Nil when blank: a section without a name is not asked for.
    private func trimmed(_ mid: String) -> String? {
        let mid = mid.trimmingCharacters(in: .whitespacesAndNewlines)
        return mid.isEmpty ? nil : mid
    }

    func getRemoteVideoTrack(peerConnection: RTCPeerConnection) -> RTCVideoTrack? {
        video(peerConnection) { !$0.hasPrefix("screen_") }
    }

    func getRemoteVideoTrackById(peerConnection: RTCPeerConnection, trackId: String) -> RTCVideoTrack? {
        video(peerConnection) { $0 == trackId }
    }

    func getRemoteVideoTrackByMid(peerConnection: RTCPeerConnection, mid: String) -> RTCVideoTrack? {
        trimmed(mid).flatMap { video(peerConnection, mid: $0) { !$0.hasPrefix("screen_") } }
    }

    func getRemoteAudioTrackById(peerConnection: RTCPeerConnection, trackId: String) -> RTCAudioTrack? {
        audio(peerConnection) { $0 == trackId }
    }

    func getRemoteAudioTrackByMid(peerConnection: RTCPeerConnection, mid: String) -> RTCAudioTrack? {
        trimmed(mid).flatMap { audio(peerConnection, mid: $0) { _ in true } }
    }

    func getRemoteScreenVideoTrack(peerConnection: RTCPeerConnection) -> RTCVideoTrack? {
        video(peerConnection) { $0.hasPrefix("screen_") }
    }

    func getRemoteScreenVideoTrackById(peerConnection: RTCPeerConnection, trackId: String) -> RTCVideoTrack? {
        video(peerConnection) { $0 == trackId }
    }

    /// A receiver keeps the name it was made with, which a section reserved before the share
    /// does not have from the screen. The description says which section is the screen's.
    func getRemoteScreenVideoTrackByMid(peerConnection: RTCPeerConnection, mid: String) -> RTCVideoTrack? {
        trimmed(mid).flatMap { video(peerConnection, mid: $0) { _ in true } }
    }

    // MARK: - Frame encryption

    func setVideoReceiverFrameCryptorReadyHandler(_ handler: (@Sendable (String) -> Void)?) {
        handlers.videoReady.withLock { $0 = handler }
    }

    func setFrameCryptorStateHandler(_ handler: (@Sendable (String, String, String) -> Void)?) {
        handlers.state.withLock { $0 = handler }
    }

    func isFrameKeyProviderReady() -> Bool { state.withLock { $0.cryptors.provider != nil } }

    func ensureKeyProvider(sharedKeyMode: Bool, ratchetSalt: Data) {
        state.withLock { _ = $0.cryptors.ensureProvider(sharedKeyMode: sharedKeyMode, ratchetSalt: ratchetSalt) }
    }

    func setSharedKey(_ key: Data, with index: Int32, ratchetSalt: Data) {
        state.withLock { $0.cryptors.setSharedKey(key, with: index, ratchetSalt: ratchetSalt) }
    }

    func setKey(_ key: Data, with index: Int32, forParticipant participantId: String, ratchetSalt: Data) {
        state.withLock { $0.cryptors.setKey(key, with: index, forParticipant: participantId, ratchetSalt: ratchetSalt) }
    }

    /// Empty when there is no such key.
    func exportKey(forParticipant participantId: String, index: Int32) -> Data {
        state.withLock { $0.cryptors.provider }?.exportKey(participantId, with: index) ?? Data()
    }

    /// Empty when there is no such key.
    func ratchetKey(forParticipant participantId: String, index: Int32) -> Data {
        state.withLock { $0.cryptors.provider }?.ratchetKey(participantId, with: index) ?? Data()
    }

    /// Drops the keys of a call that ended. A new attempt in the same call keeps them
    /// (`resetPeerConnectionForRetry`).
    func resetFrameKeyProviderForHangup() {
        state.withLock { $0.cryptors.resetProvider() }
    }

    /// False when there is no connection or no key provider yet.
    func createSenderEncryptedFrame(participant: String, connectionId: String) -> Bool {
        state.withLock { state in
            guard let connection = state.connection, state.cryptors.provider != nil else { return false }
            state.cryptors.attachSenders(connection.senders, participantId: participant)
            return true
        }
    }

    func createScreenSenderEncryptedFrame(participant: String, connectionId: String, trackId: String? = nil) {
        state.withLock { state in
            guard let connection = state.connection else { return }
            state.cryptors.attachScreenSender(connection.senders, participantId: participant, trackId: trackId)
        }
    }

    func createReceiverEncryptedFrame(participant: String, connectionId: String, trackKind: String? = nil, trackId: String? = nil) {
        state.withLock { state in
            guard let connection = state.connection else { return }
            state.cryptors.attachReceivers(connection.receivers, participantId: participant, kind: trackKind, trackId: trackId)
        }
    }

    func disposeReceiverCryptors(forParticipant participantId: String) {
        state.withLock { $0.cryptors.disposeReceivers(for: participantId) }
    }

    func hasAudioReceiverCryptor(for participant: String) -> Bool {
        state.withLock { $0.cryptors.hasAudioReceiver(for: participant) }
    }

    func holdRemoteAudioUntilCryptorAttached(_ receiver: RTCRtpReceiver) {
        state.withLock { $0.cryptors.holdUntilAttached(receiver) }
    }

    // MARK: - Statistics

    private func statistics() async -> [RTCStatistics]? {
        guard let connection = state.withLock({ $0.connection }) else { return nil }
        let report = await withCheckedContinuation { continuation in
            connection.statistics { continuation.resume(returning: $0) }
        }
        return Array(report.statistics.values)
    }

    func getAdaptiveNetworkStats() async -> AndroidAdaptiveNetworkStats {
        var stats = AndroidAdaptiveNetworkStats()
        for entry in await statistics() ?? [] {
            if entry.isInboundVideo {
                stats.inboundVideoPacketsReceived += entry.count("packetsReceived")
                stats.inboundVideoPacketsLost += max(0, entry.count("packetsLost"))
            } else if entry.type == "candidate-pair" {
                stats.availableOutgoingBitrateBps = (entry.values["availableOutgoingBitrate"] as? NSNumber)?.doubleValue
                stats.currentRttSeconds = (entry.values["currentRoundTripTime"] as? NSNumber)?.doubleValue
            }
        }
        return stats
    }

    /// Nil without a connection.
    func getInboundRemoteVideoCounters() async -> AndroidInboundVideoCounters? {
        guard let video = await statistics()?.filter(\.isInboundVideo) else { return nil }
        return AndroidInboundVideoCounters(packetsReceived: video.reduce(0) { $0 + $1.count("packetsReceived") },
                                           framesDecoded: video.reduce(0) { $0 + $1.count("framesDecoded") })
    }
}

extension RTCStatistics {
    fileprivate var isInboundVideo: Bool { type == "inbound-rtp" && values["kind"] as? NSString == "video" }
    fileprivate func count(_ name: String) -> Int64 { (values[name] as? NSNumber)?.int64Value ?? 0 }
}
#endif
