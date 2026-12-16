//
//  RTCPeerConnection.swift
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

import Foundation
import Logging
import SwiftRTC
import Synchronization

public protocol RTCPeerConnectionDelegate: AnyObject, Sendable {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState)
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState)
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState)
    func peerConnection(_ peerConnection: RTCPeerConnection, didChangeStandardizedIceConnectionState newState: RTCIceConnectionState)
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate)
    func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver)
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream])
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream)
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream)
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel)
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove rtpReceiver: RTCRtpReceiver)
    /// The device changed network: the next offer moves the call there.
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection)
}

extension RTCPeerConnectionDelegate {
    /// Only Android acts on it.
    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove rtpReceiver: RTCRtpReceiver) {}
}

/// Makes connections, tracks and sources.
final class RTCPeerConnectionFactory: Sendable {
    let audioDeviceModule = RTCCallAudio.shared

    func peerConnection(with configuration: RTCConfiguration, constraints: RTCMediaConstraints,
                        delegate: (any RTCPeerConnectionDelegate)?) -> RTCPeerConnection? {
        RTCPeerConnection(configuration: configuration, delegate: delegate)
    }

    func videoSource() -> RTCVideoSource { RTCVideoSource() }
    func screenSource() -> RTCVideoSource { RTCVideoSource(isScreen: true) }
    func audioSource(with constraints: RTCMediaConstraints?) -> RTCAudioSource { RTCAudioSource() }
    func videoTrack(with source: RTCVideoSource, trackId: String) -> RTCVideoTrack { RTCVideoTrack(trackId: trackId, source: source) }
    func audioTrack(with source: RTCAudioSource, trackId: String) -> RTCAudioTrack { RTCAudioTrack(trackId: trackId) }
    func audioTrack(withTrackId trackId: String) -> RTCAudioTrack { RTCAudioTrack(trackId: trackId) }
}

/// One call leg. Tracks, senders and transceivers are plain objects that change at once;
/// SwiftRTC hears of them with the next offer or answer.
///
/// SwiftRTC makes a description and applies it in one step, where `RTCSession` creates
/// one, edits its text and then applies it. So `offer` and `answer` apply SwiftRTC's
/// description privately (an answer as a provisional one, which leaves the offer open),
/// and `setLocalDescription` puts the edited directions into effect. Between
/// the two, states and candidates wait in `held`.
///
/// Until the peer answers, a further `offer` is the same SwiftRTC offer with the
/// directions and names of the moment: SwiftRTC takes the directions as they are when the
/// answer comes, and the sections keep their numbers, which a new first offer would not.
public class RTCPeerConnection: NSObject, @unchecked Sendable {
    private enum Report: Sendable {
        case candidate(String)
        case gathered
        case connection(PeerConnection.ConnectionState)
        case dataChannel(DataChannel)
    }

    private struct State {
        var engine: PeerConnection?
        var tasks: [Task<Void, Never>] = []
        weak var delegate: (any RTCPeerConnectionDelegate)?
        var transceivers: [RTCRtpTransceiver] = []
        var remoteStreams: [String: RTCMediaStream] = [:]
        var signaling = RTCSignalingState.stable
        var gathering = RTCIceGatheringState.new
        var ice = RTCIceConnectionState.new
        var connection = RTCPeerConnectionState.new
        var stable: (local: RTCSessionDescription?, remote: RTCSessionDescription?)
        var pending: (local: RTCSessionDescription?, remote: RTCSessionDescription?)
        /// SwiftRTC's offer that the peer has not answered, applied by the caller or not.
        var openOffer: String?
        /// Found since SwiftRTC last made an offer.
        var candidates: [String] = []
        /// The description made by `offer` or `answer` and not yet applied by the caller.
        var prepared: RTCSessionDescription?
        /// Reports kept back while a description is prepared; nil passes them on.
        var held: [Report]?
        /// The last negotiation call, which the next one waits for.
        var turn: Task<Void, Never>?
    }

    let configuration: RTCConfiguration
    private let state: Mutex<State>
    private let playout = Playout()
    private let addresses: @Sendable () -> Set<String>

    /// `addresses` are the device's own; tests pass others.
    init(configuration: RTCConfiguration, delegate: (any RTCPeerConnectionDelegate)?,
         addresses: @escaping @Sendable () -> Set<String> = { Set(((try? LocalAddresses.usable()) ?? []).compactMap(\.ipAddress)) }) {
        self.configuration = configuration
        self.addresses = addresses
        state = Mutex(State(delegate: delegate))
    }

    deinit { tearDown() }

    public var delegate: (any RTCPeerConnectionDelegate)? {
        get { state.withLock { $0.delegate } }
        set { state.withLock { $0.delegate = newValue } }
    }

    var transceivers: [RTCRtpTransceiver] { state.withLock { $0.transceivers } }
    var senders: [RTCRtpSender] { transceivers.map(\.sender) }
    var receivers: [RTCRtpReceiver] { transceivers.map(\.receiver) }
    var signalingState: RTCSignalingState { state.withLock { $0.signaling } }
    var iceGatheringState: RTCIceGatheringState { state.withLock { $0.gathering } }
    var iceConnectionState: RTCIceConnectionState { state.withLock { $0.ice } }
    var connectionState: RTCPeerConnectionState { state.withLock { $0.connection } }
    var localDescription: RTCSessionDescription? { state.withLock { $0.pending.local ?? $0.stable.local } }
    var remoteDescription: RTCSessionDescription? { state.withLock { $0.pending.remote ?? $0.stable.remote } }

    // MARK: Tracks

    /// Sends `track` on a transceiver that has never sent, or on a new one (RFC 8829
    /// section 5.2.3). Nil once closed.
    func add(_ track: RTCMediaStreamTrack, streamIds: [String]) -> RTCRtpSender? {
        let type: RTCRtpMediaType = track is RTCAudioTrack ? .audio : .video
        let transceiver: RTCRtpTransceiver? = state.withLock { state in
            guard state.signaling != .closed else { return nil }
            if let free = state.transceivers.first(where: { $0.mediaType == type && $0.sender.track == nil && !$0.state.withLock { $0.hasSent } }) {
                free.state.withLock { $0.direction = RTCRtpTransceiverDirection(sends: true, receives: $0.direction.receives) }
                return free
            }
            let isTaken = state.transceivers.contains { $0.sender.senderId == track.trackId }
            let new = RTCRtpTransceiver(mediaType: type, direction: .sendRecv, senderId: isTaken ? UUID().uuidString : track.trackId,
                                        receiverId: UUID().uuidString, isForTrack: true)
            state.transceivers.append(new)
            return new
        }
        guard let sender = transceiver?.sender else { return nil }
        sender.streamIds = streamIds
        sender.track = track
        return sender
    }

    /// Stops sending on `sender`, whose transceiver goes on receiving. False when it is
    /// not one of this connection's.
    func removeTrack(_ sender: RTCRtpSender) -> Bool {
        guard signalingState != .closed, let transceiver = transceivers.first(where: { $0.sender === sender }) else { return false }
        sender.track = nil
        transceiver.state.withLock { $0.direction = RTCRtpTransceiverDirection(sends: false, receives: $0.direction.receives) }
        return true
    }

    func addTransceiver(of type: RTCRtpMediaType, init options: RTCRtpTransceiverInit = RTCRtpTransceiverInit()) -> RTCRtpTransceiver? {
        addTransceiver(of: type, track: nil, options)
    }

    /// A section of its own for `track`, which descriptions name after it.
    func addTransceiver(with track: RTCMediaStreamTrack, init options: RTCRtpTransceiverInit) -> RTCRtpTransceiver? {
        addTransceiver(of: track is RTCAudioTrack ? .audio : .video, track: track, options)
    }

    private func addTransceiver(of type: RTCRtpMediaType, track: RTCMediaStreamTrack?, _ options: RTCRtpTransceiverInit) -> RTCRtpTransceiver? {
        let transceiver = RTCRtpTransceiver(mediaType: type, direction: options.direction, senderId: track?.trackId ?? UUID().uuidString,
                                            receiverId: UUID().uuidString, isForTrack: false)
        transceiver.sender.track = track
        transceiver.sender.streamIds = options.streamIds
        return state.withLock { state in
            guard state.signaling != .closed else { return nil }
            state.transceivers.append(transceiver)
            return transceiver
        }
    }

    // MARK: Negotiation

    func offer(for constraints: RTCMediaConstraints) async throws -> RTCSessionDescription {
        try await inTurn { [self] in
            let engine = try await engine()
            guard [.stable, .haveLocalOffer].contains(signalingState) else { throw RTCEngineError.wrongState(signalingState) }
            receive(.audio, constraints.flag(kRTCMediaConstraintsOfferToReceiveAudio))
            receive(.video, constraints.flag(kRTCMediaConstraintsOfferToReceiveVideo))
            let (open, isFirst) = state.withLock { ($0.openOffer, $0.stable.local == nil) }
            let restarts = constraints.flag(kRTCMediaConstraintsIceRestart) == true && !isFirst
            let hasNew = transceivers.contains { $0.state.withLock { $0.engine } == nil }
            if let open, !restarts, !hasNew {
                return await prepare(.offer, from: Self.adding(state.withLock { $0.candidates }, to: open))
            }

            if open != nil { try await engine.rollback() }
            if restarts { await engine.restartICE() }
            try await handOver(transceivers, to: engine)
            state.withLock { $0.held = $0.held ?? []; $0.candidates = [] }
            let made = try await engine.setLocalDescription().sdp
            state.withLock { $0.openOffer = made }
            return await prepare(.offer, from: made)
        }
    }

    func answer(for constraints: RTCMediaConstraints) async throws -> RTCSessionDescription {
        try await inTurn { [self] in
            let engine = try await engine()
            guard signalingState == .haveRemoteOffer else { throw RTCEngineError.wrongState(signalingState) }
            try await handOver(transceivers.filter { $0.state.withLock { $0.engine } != nil }, to: engine)
            state.withLock { $0.held = $0.held ?? [] }
            return await prepare(.answer, from: try await engine.setLocalProvisionalAnswer().sdp)
        }
    }

    func setLocalDescription(_ description: RTCSessionDescription) async throws {
        try await inTurn { [self] in
            let engine = try await engine()
            let signaling = signalingState
            switch (description.type, signaling) {
            case (.offer, .stable), (.offer, .haveLocalOffer):
                try await apply(description, to: engine)
                settle(.haveLocalOffer) { $0.pending.local = description }
            case (.answer, .haveRemoteOffer):
                try await apply(description, to: engine)
                _ = try await engine.setLocalDescription()
                await readMids()
                settle(.stable) { $0.stable = (description, $0.pending.remote); $0.pending = (nil, nil) }
                noteSending()
            case (.rollback, .haveLocalOffer):
                try await engine.rollback()
                await readMids()
                settle(.stable) { $0.pending = (nil, nil); $0.openOffer = nil; $0.prepared = nil }
            default:
                throw RTCEngineError.wrongState(signaling)
            }
            if description.type != .rollback { startGathering() }
            release()
        }
    }

    func setRemoteDescription(_ description: RTCSessionDescription) async throws {
        try await inTurn { [self] in
            let engine = try await engine()
            let signaling = signalingState
            let sections = RTCSdpSection.sections(of: description.sdp)
            switch (description.type, signaling) {
            case (.offer, .stable):
                try await handOver(transceiversForOffer(sections), to: engine)
                try await engine.setRemoteDescription(.init(type: .offer, sdp: description.sdp))
                // The peer's offer replaced one this side made and never applied.
                state.withLock { $0.prepared = nil; $0.openOffer = nil }
                await adoptNewTransceivers(of: engine, sections: sections)
                await readMids()
                settle(.haveRemoteOffer) { $0.pending.remote = description }
                release()
            case (.answer, .haveLocalOffer):
                try await engine.setRemoteDescription(.init(type: .answer, sdp: description.sdp))
                settle(.stable) { $0.stable = ($0.pending.local, description); $0.pending = (nil, nil); $0.openOffer = nil }
                noteSending()
            default:
                throw RTCEngineError.wrongState(signaling)
            }
            noteReceiving(sections)
        }
    }

    func add(_ candidate: RTCIceCandidate) async throws {
        try await inTurn { [self] in
            let engine = try await engine()
            guard !candidate.sdp.isEmpty else { return await engine.endOfRemoteCandidates() }
            try await engine.addRemoteCandidate(candidate.sdp)
        }
    }

    public func close() {
        guard state.withLock({ $0.signaling }) != .closed else { return }
        let delegate = state.withLock { state in
            state.signaling = .closed
            state.ice = .closed
            state.connection = .closed
            return state.delegate
        }
        tearDown()
        delegate?.peerConnection(self, didChange: RTCIceConnectionState.closed)
        delegate?.peerConnection(self, didChange: RTCSignalingState.closed)
    }

    private func tearDown() {
        let (engine, tasks, transceivers) = state.withLock { state in
            defer { state.engine = nil }
            return (state.engine, state.tasks, state.transceivers)
        }
        for task in tasks { task.cancel() }
        for transceiver in transceivers {
            transceiver.sender.detach()
            transceiver.receiver.detach()
        }
        RTCCallAudio.shared.end(for: ObjectIdentifier(self))
        if let engine { Task { await engine.close() } }
    }

    /// Runs one negotiation call at a time, in the order they were made.
    private func inTurn<Result: Sendable>(_ work: @escaping @Sendable () async throws -> Result) async throws -> Result {
        let task = state.withLock { state in
            let previous = state.turn
            let task = Task {
                await previous?.value
                return try await work()
            }
            state.turn = Task { _ = await task.result }
            return task
        }
        return try await task.value
    }

    /// SwiftRTC's connection, made with the first negotiation call: its servers' names
    /// are looked up first.
    private func engine() async throws -> PeerConnection {
        guard signalingState != .closed else { throw RTCEngineError.closed }
        if let engine = state.withLock({ $0.engine }) { return engine }
        var options = PeerConnection.Configuration()
        // Post-quantum with a peer that has it; an SFU on Google's WebRTC may not.
        options.policy = .preferred
        options.waitForCandidates = false
        options.relayOnly = configuration.iceTransportPolicy == .relay
        options.dscp = configuration.enableDscp ? 46 : nil
        options.videoCodecs = Self.videoCodecs
        // Beside each packet of sound, how loud it is: the SFU cannot hear who speaks when frames are sealed.
        options.audioLevels = true
        options.logger = Logger(label: "[SwiftRTC]", factory: { NeedleTailLogHandler(label: $0) })
        if configuration.requiresFrameEncryption {
            options.frameEncryption = RTCFrameCryptorKeyProvider.cipherSuite
            options.usesFrameCryptors = true
            options.frameEncryptionFormat = .insideCodec
        }
        for server in configuration.iceServers {
            for url in server.urlStrings {
                do {
                    try await options.addICEServers([url], username: server.username, credential: server.credential)
                } catch {
                    options.logger.warning("ICE server left out", metadata: ["url": "\(url)", "error": "\(error)"])
                }
            }
        }
        let engine = try PeerConnection(configuration: options)
        let reports = engine.events
        let events = Task { [weak self] in
            for await event in reports {
                guard let self else { return }
                switch event {
                case .localCandidate(let text): self.report(.candidate(text))
                case .gatheringComplete: self.report(.gathered)
                case .connectionStateChanged(let new): self.report(.connection(new))
                case .dataChannel(let channel): self.report(.dataChannel(channel))
                default: break
                }
            }
        }
        let isClosed = state.withLock { state in
            guard state.signaling != .closed else { return true }
            state.engine = engine
            state.tasks = [events, followNetwork(for: engine)]
            return false
        }
        guard isClosed else { return engine }
        events.cancel()
        await engine.close()
        throw RTCEngineError.closed
    }

    /// Tells SwiftRTC and the session when the device changes network (Wi-Fi to cellular, say),
    /// once no description is waiting for its answer. SwiftRTC's own `followNetworkChanges` says
    /// so with `negotiationNeeded`, which comes for tracks too, and those `RTCSession` offers itself.
    private func followNetwork(for engine: PeerConnection) -> Task<Void, Never> {
        Task { [weak self, addresses] in
            var known = addresses()
            while true {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self else { return }
                let now = addresses()
                // With no network at all, the next address to appear is the change.
                if now.isEmpty { known = now }
                guard now != known, self.signalingState == .stable, self.remoteDescription != nil else { continue }
                known = now
                await engine.networkChanged()
                self.delegate?.peerConnectionShouldNegotiate(self)
            }
        }
    }

    /// What the platform encodes and decodes. H.264 first, which phones do in hardware, then VP8,
    /// for a peer without it or a group call where somebody is; the SFU picks for the group.
    private static let videoCodecs: [VideoCodecKind] = {
        let usable = PlatformCodecs.capabilities().video.filter { $0.encode && $0.decode }.map(\.codec)
        let preferred = [VideoCodecKind.h264, .vp8].filter(usable.contains)
        return preferred + usable.filter { !preferred.contains($0) }
    }()

    /// `OfferToReceiveAudio` and `OfferToReceiveVideo`: false takes the receiving side
    /// away, true makes sure one transceiver receives.
    private func receive(_ type: RTCRtpMediaType, _ wanted: Bool?) {
        guard let wanted else { return }
        let receiving = transceivers.filter { $0.mediaType == type && $0.direction.receives }
        if !wanted {
            for transceiver in receiving {
                transceiver.state.withLock { $0.direction = RTCRtpTransceiverDirection(sends: $0.direction.sends, receives: false) }
            }
        } else if receiving.isEmpty {
            let options = RTCRtpTransceiverInit()
            options.direction = .recvOnly
            _ = addTransceiver(of: type, init: options)
        }
    }

    /// Gives SwiftRTC the transceivers it does not have yet and every direction as it is now.
    private func handOver(_ transceivers: [RTCRtpTransceiver], to engine: PeerConnection) async throws {
        for transceiver in transceivers {
            let (known, direction) = transceiver.state.withLock { ($0.engine, $0.direction) }
            if let known {
                await known.setDirection(MediaDirection(direction))
            } else {
                attach(try await engine.addTransceiver(transceiver.mediaType == .audio ? .audio : .video, direction: MediaDirection(direction)), to: transceiver)
            }
        }
    }

    private func attach(_ engine: Transceiver, to transceiver: RTCRtpTransceiver) {
        transceiver.state.withLock { $0.engine = engine }
        transceiver.sender.attach(engine)
        transceiver.receiver.attach(engine, playout: playout)
    }

    /// Those a peer's offer may take: the ones already negotiated, and the ones made for a
    /// track when the offer has a new section that receives their kind (RFC 8829 section 5.10).
    private func transceiversForOffer(_ sections: [RTCSdpSection]) -> [RTCRtpTransceiver] {
        let all = transceivers, known = Set(all.map(\.mid))
        let open = sections.filter { !known.contains($0.mid) && $0.direction.receives }
        return all.filter { transceiver in
            transceiver.state.withLock { $0.engine } != nil
                || transceiver.isForTrack && open.contains { transceiver.mediaType == .audio ? $0.isAudio : $0.isVideo }
        }
    }

    /// Transceivers SwiftRTC made for sections of the peer's offer. Each receiver is named
    /// after the track the peer sends there.
    private func adoptNewTransceivers(of engine: PeerConnection, sections: [RTCSdpSection]) async {
        guard let snapshot = await engine.stateUpdates().first(where: { _ in true }) else { return }
        let known = Set(transceivers.compactMap { $0.state.withLock { $0.engine.map(ObjectIdentifier.init) } })
        for new in snapshot.transceivers where !known.contains(ObjectIdentifier(new.transceiver)) {
            guard let section = sections.first(where: { $0.mid == new.mid }), !section.isRejected else { continue }
            let transceiver = RTCRtpTransceiver(mediaType: new.kind == .audio ? .audio : .video, direction: .recvOnly, senderId: UUID().uuidString,
                                                receiverId: section.trackId ?? UUID().uuidString, isForTrack: false)
            attach(new.transceiver, to: transceiver)
            state.withLock { $0.transceivers.append(transceiver) }
        }
    }

    private func readMids() async {
        for transceiver in transceivers {
            guard let engine = transceiver.state.withLock({ $0.engine }) else { continue }
            let mid = await engine.mid ?? ""
            transceiver.state.withLock { $0.mid = mid }
        }
    }

    /// What a section says about this side.
    struct LocalSide {
        var direction: RTCRtpTransceiverDirection
        var trackId: String
        var streamIds: [String]
    }

    /// Keeps SwiftRTC's description until the caller applies it. This side's tracks go by
    /// their own names in it: SwiftRTC takes names of 64 characters at most.
    private func prepare(_ type: RTCSdpType, from sdp: String) async -> RTCSessionDescription {
        // An answer's directions are SwiftRTC's: they depend on the offer.
        let directions = type == .answer ? Dictionary(RTCSdpSection.sections(of: sdp).map { ($0.mid, $0.direction) }) { first, _ in first } : [:]
        var sides: [String: LocalSide] = [:]
        for transceiver in transceivers {
            guard let mid = await transceiver.state.withLock({ $0.engine })?.mid else { continue }
            sides[mid] = LocalSide(direction: directions[mid] ?? transceiver.direction, trackId: transceiver.sender.senderId,
                                   streamIds: transceiver.sender.streamIds)
        }
        let description = RTCSessionDescription(type: type, sdp: Self.writing(sides, into: sdp))
        state.withLock { $0.prepared = description }
        return description
    }

    static func writing(_ sides: [String: LocalSide], into sdp: String) -> String {
        var sections: [[Substring]] = [[]]
        for line in sdp.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("m=") { sections.append([]) }
            sections[sections.count - 1].append(line)
        }
        let lines = sections.flatMap { section -> [String] in
            guard let mid = section.first(where: { $0.hasPrefix("a=mid:") })?.dropFirst(6), let side = sides[String(mid)] else {
                return section.map(String.init)
            }
            let direction = switch side.direction {
            case .sendRecv: "a=sendrecv"
            case .sendOnly: "a=sendonly"
            case .recvOnly: "a=recvonly"
            case .inactive, .stopped: "a=inactive"
            }
            let streams = side.streamIds.isEmpty ? ["-"] : side.streamIds
            let names = side.direction.sends ? streams.map { "a=msid:\($0) \(side.trackId)" } : []
            return section.flatMap { line -> [String] in
                switch line {
                case "a=sendrecv", "a=sendonly", "a=recvonly", "a=inactive": [direction] + names
                default: line.hasPrefix("a=msid:") ? [] : [String(line)]
                }
            }
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// An offer that goes out again, with the candidates found meanwhile: those sent beside the
    /// first may be lost with it. Everything is bundled on the first section.
    private static func adding(_ candidates: [String], to offer: String) -> String {
        var lines = offer.split(whereSeparator: \.isNewline).map(String.init)
        guard let mid = lines.firstIndex(where: { $0.hasPrefix("a=mid:") }) else { return offer }
        lines.insert(contentsOf: candidates.map { "a=candidate:\($0)" }.filter { !lines.contains($0) }, at: mid + 1)
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Puts the directions of the prepared description, as the caller edited it, into effect.
    private func apply(_ description: RTCSessionDescription, to engine: PeerConnection) async throws {
        guard let prepared = state.withLock({ $0.prepared }), prepared.type == description.type else { throw RTCEngineError.noOffer }
        let edited = RTCSdpSection.sections(of: description.sdp)
        await readMids()
        for transceiver in transceivers {
            guard let section = edited.first(where: { $0.mid == transceiver.mid }), let known = transceiver.state.withLock({ $0.engine }) else { continue }
            await known.setDirection(MediaDirection(section.direction))
        }
        state.withLock { $0.prepared = nil }
    }

    // MARK: Reports

    private func settle(_ signaling: RTCSignalingState, _ change: (inout State) -> Void) {
        let delegate: (any RTCPeerConnectionDelegate)? = state.withLock { state in
            guard state.signaling != .closed else { return nil }
            change(&state)
            guard state.signaling != signaling else { return nil }
            state.signaling = signaling
            return state.delegate
        }
        delegate?.peerConnection(self, didChange: signaling)
    }

    private func startGathering() {
        let delegate = state.withLock { state -> (any RTCPeerConnectionDelegate)? in
            guard state.gathering == .new else { return nil }
            state.gathering = .gathering
            return state.delegate
        }
        delegate?.peerConnection(self, didChange: RTCIceGatheringState.gathering)
    }

    /// Passes on what was held back while a description was prepared.
    private func release() {
        let held = state.withLock { state in
            defer { state.held = nil }
            return state.held ?? []
        }
        for report in held { self.report(report) }
    }

    private func report(_ report: Report) {
        let (delegate, isHeld) = state.withLock { state in
            if state.held != nil { state.held?.append(report) }
            return (state.delegate, state.held != nil || state.signaling == .closed)
        }
        guard !isHeld else { return }
        switch report {
        case .candidate(let text):
            state.withLock { $0.candidates.append(text) }
            // Everything is bundled on the first section.
            let mid = localDescription.flatMap { RTCSdpSection.sections(of: $0.sdp).first?.mid }
            delegate?.peerConnection(self, didGenerate: RTCIceCandidate(sdp: "candidate:" + text, sdpMLineIndex: 0, sdpMid: mid))
        case .gathered:
            state.withLock { $0.gathering = .complete }
            delegate?.peerConnection(self, didChange: RTCIceGatheringState.complete)
        case .connection(let new):
            let (ice, connection): (RTCIceConnectionState, RTCPeerConnectionState)
            switch new {
            case .new: return
            case .connecting: (ice, connection) = (.checking, .connecting)
            case .connected: (ice, connection) = (.connected, .connected)
            case .failed: (ice, connection) = (.failed, .failed)
            case .closed: (ice, connection) = (.closed, .closed)
            }
            state.withLock { ($0.ice, $0.connection) = (ice, connection) }
            if ice == .connected, transceivers.contains(where: { $0.mediaType == .audio }) { RTCCallAudio.shared.begin(for: self) }
            delegate?.peerConnection(self, didChange: ice)
            delegate?.peerConnection(self, didChangeStandardizedIceConnectionState: ice)
        case .dataChannel(let channel):
            delegate?.peerConnection(self, didOpen: RTCDataChannel(label: channel.label, engine: channel))
        }
    }

    private func noteSending() {
        for transceiver in transceivers {
            transceiver.state.withLock { $0.hasSent = $0.hasSent || !$0.mid.isEmpty && $0.direction.sends }
        }
    }

    /// Announces the tracks and streams the peer began to send with a description, and those
    /// that ended (RFC 8829 section 5.10).
    private func noteReceiving(_ sections: [RTCSdpSection]) {
        var started: [(RTCRtpTransceiver, [RTCMediaStream])] = []
        var ended: [RTCRtpReceiver] = []
        var streams: [String: RTCMediaStream] = [:]
        let old = state.withLock { $0.remoteStreams }
        // A section that is rejected is gone for good, and so is one whose place another has
        // taken. Its track goes, or it would be found in place of a later one by the same name.
        let open = Set(sections.lazy.filter { !$0.isRejected }.map(\.mid))
        let gone = state.withLock { state in
            let gone = state.transceivers.filter { !$0.mid.isEmpty && !open.contains($0.mid) }
            state.transceivers.removeAll { transceiver in gone.contains { $0 === transceiver } }
            return gone
        }
        for transceiver in gone {
            if transceiver.state.withLock({ $0.isReceiving }) { ended.append(transceiver.receiver) }
            transceiver.receiver.track?.end()
            transceiver.sender.detach()
            transceiver.receiver.detach()
        }
        for section in sections {
            guard let transceiver = transceivers.first(where: { $0.mid == section.mid }) else { continue }
            let sends = section.direction.sends
            let wasReceiving = transceiver.state.withLock { state in
                defer { state.isReceiving = sends }
                return state.isReceiving
            }
            guard sends else {
                // It can begin again.
                if wasReceiving { ended.append(transceiver.receiver) }
                continue
            }
            for id in section.streamIds where streams[id] == nil { streams[id] = old[id] ?? RTCMediaStream(streamId: id) }
            if !wasReceiving { started.append((transceiver, section.streamIds.compactMap { streams[$0] })) }
        }
        let delegate = state.withLock { state in
            state.remoteStreams = streams
            return state.delegate
        }
        for receiver in ended { delegate?.peerConnection(self, didRemove: receiver) }
        for (transceiver, streams) in started {
            delegate?.peerConnection(self, didStartReceivingOn: transceiver)
            delegate?.peerConnection(self, didAdd: transceiver.receiver, streams: streams)
        }
        for (id, stream) in streams where old[id] == nil { delegate?.peerConnection(self, didAdd: stream) }
        for (id, stream) in old where streams[id] == nil { delegate?.peerConnection(self, didRemove: stream) }
    }

    // MARK: Statistics

    /// The counters `RTCSession` reads, under the names of the W3C's WebRTC statistics.
    func statistics(completionHandler: @escaping @Sendable (RTCStatisticsReport) -> Void) {
        Task { completionHandler(await report()) }
    }

    private func report() async -> RTCStatisticsReport {
        guard let engine = state.withLock({ $0.engine }) else { return RTCStatisticsReport(statistics: [:]) }
        let counts = await engine.statistics()
        var entries: [RTCStatistics] = []
        for stream in counts.streams {
            guard let transceiver = transceivers.first(where: { $0.state.withLock { $0.engine } === stream.transceiver }) else { continue }
            var common: [String: NSObject] = ["kind": NSString(string: stream.kind.rawValue), "mid": NSString(string: stream.mid ?? ""), "transportId": NSString(string: "transport")]
            if let codec = stream.codec { common["codecId"] = NSString(string: codec) }
            if let inbound = stream.inbound {
                var values = common
                values["ssrc"] = stream.remoteSSRC.map { NSNumber(value: $0) }
                values["trackIdentifier"] = NSString(string: transceiver.receiver.receiverId)
                values["packetsReceived"] = NSNumber(value: inbound.packetsReceived)
                values["bytesReceived"] = NSNumber(value: inbound.bytesReceived)
                values["packetsLost"] = NSNumber(value: inbound.packetsLost)
                // As in Google WebRTC, those the decoder gets. `inbound.framesReceived` also counts
                // the ones that did not open, and those held back after a loss until a keyframe.
                values["framesReceived"] = NSNumber(value: stream.framesDelivered)
                values["framesDecoded"] = NSNumber(value: transceiver.receiver.framesDecoded)
                entries.append(RTCStatistics(id: "in-\(stream.mid ?? "")", type: "inbound-rtp", values: values))
            }
            if let outbound = stream.outbound {
                var values = common
                values["ssrc"] = stream.localSSRC.map { NSNumber(value: $0) }
                values["trackIdentifier"] = NSString(string: transceiver.sender.senderId)
                values["packetsSent"] = NSNumber(value: outbound.packetsSent)
                values["bytesSent"] = NSNumber(value: outbound.bytesSent)
                values["framesSent"] = NSNumber(value: outbound.framesSent)
                values["framesEncoded"] = NSNumber(value: await transceiver.sender.framesEncoded)
                entries.append(RTCStatistics(id: "out-\(stream.mid ?? "")", type: "outbound-rtp", values: values))
            }
        }
        if connectionState == .connected {
            var pair: [String: NSObject] = [
                "selected": NSNumber(value: true), "nominated": NSNumber(value: true), "state": NSString(string: "succeeded"),
                "availableOutgoingBitrate": NSNumber(value: counts.transport.availableOutgoingBitrate),
            ]
            if let time = counts.transport.roundTripTime { pair["currentRoundTripTime"] = NSNumber(value: time / .seconds(1)) }
            entries.append(RTCStatistics(id: "pair", type: "candidate-pair", values: pair))
            entries.append(RTCStatistics(id: "transport", type: "transport", values: ["dtlsState": NSString(string: "connected")]))
        }
        return RTCStatisticsReport(statistics: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }))
    }
}

extension MediaDirection {
    fileprivate init(_ direction: RTCRtpTransceiverDirection) {
        self = switch direction {
        case .sendRecv: .sendrecv
        case .sendOnly: .sendonly
        case .recvOnly: .recvonly
        case .inactive, .stopped: .inactive
        }
    }
}

struct RTCStatistics: @unchecked Sendable {
    let id: String
    let type: String
    let values: [String: NSObject]
}

struct RTCStatisticsReport: Sendable {
    let statistics: [String: RTCStatistics]
}

// MARK: - Data channels

public protocol RTCDataChannelDelegate: AnyObject, Sendable {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel)
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer)
}

public struct RTCDataBuffer: Sendable {
    public let data: Data
    public let isBinary: Bool

    public init(data: Data, isBinary: Bool) {
        self.data = data
        self.isBinary = isBinary
    }
}

/// A channel the peer opened. `RTCSession` opens none itself.
public final class RTCDataChannel: NSObject, @unchecked Sendable {
    private struct State {
        weak var delegate: (any RTCDataChannelDelegate)?
        var readyState = RTCDataChannelState.connecting
        var reader: Task<Void, Never>?
    }

    public let label: String
    private let state = Mutex(State())

    /// `engine` is nil only in tests, which call the delegate themselves.
    init(label: String, engine: DataChannel? = nil) {
        self.label = label
        super.init()
        guard let engine else { return }
        let reader = Task { [weak self] in
            for await event in engine.events {
                guard let self else { return }
                switch event {
                case .opened: self.become(.open)
                case .message(.text(let text)): self.delegate?.dataChannel(self, didReceiveMessageWith: .init(data: Data(text.utf8), isBinary: false))
                case .message(.binary(let bytes)): self.delegate?.dataChannel(self, didReceiveMessageWith: .init(data: Data(bytes.readableBytesView), isBinary: true))
                case .closed: self.become(.closed)
                }
            }
        }
        state.withLock { $0.reader = reader }
    }

    deinit { state.withLock { $0.reader?.cancel() } }

    public var readyState: RTCDataChannelState { state.withLock { $0.readyState } }

    public var delegate: (any RTCDataChannelDelegate)? {
        get { state.withLock { $0.delegate } }
        set { state.withLock { $0.delegate = newValue } }
    }

    private func become(_ new: RTCDataChannelState) {
        state.withLock { $0.readyState = new }
        delegate?.dataChannelDidChangeState(self)
    }
}
