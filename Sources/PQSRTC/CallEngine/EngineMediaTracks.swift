//
//  EngineMediaTracks.swift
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

/// A camera's or screen's pictures, given to every track made from it.
final class EngineVideoSource: NSObject, Sendable {
    private let outputs = Mutex<[ObjectIdentifier: @Sendable (EngineVideoFrame) -> Void]>([:])
    /// The last picture of a screen, and when it came.
    private let last = Mutex<(frame: EngineVideoFrame, at: ContinuousClock.Instant)?>(nil)
    private let repeater = Mutex<Task<Void, Never>?>(nil)
    let isScreen: Bool

    /// A screen gives a picture only when it changes. `isScreen` sends the last one again
    /// once a second while it is still, so a viewer who joins or lost it gets to see it.
    init(isScreen: Bool = false) {
        self.isScreen = isScreen
        super.init()
        guard isScreen else { return }
        repeater.withLock {
            $0 = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    self?.repeatLast()
                }
            }
        }
    }

    deinit { repeater.withLock { $0?.cancel() } }

    func deliver(_ frame: EngineVideoFrame) {
        if isScreen { last.withLock { $0 = (frame, .now) } }
        send(frame)
    }

    private func repeatLast() {
        let still: EngineVideoFrame? = last.withLock { last in
            guard let (frame, time) = last, time.duration(to: .now) >= .seconds(1) else { return nil }
            let again = frame.later(by: time.duration(to: .now))
            last = (again, .now)
            return again
        }
        if let still { send(still) }
    }

    private func send(_ frame: EngineVideoFrame) {
        for output in outputs.withLock({ Array($0.values) }) { output(frame) }
    }

    fileprivate func add(_ track: EngineVideoTrack) {
        outputs.withLock { $0[ObjectIdentifier(track)] = { [weak track] in track?.deliver($0) } }
    }

    fileprivate func remove(_ id: ObjectIdentifier) {
        outputs.withLock { $0[id] = nil }
    }
}

#if !os(Android)
extension EngineVideoSource: EngineVideoCapturerDelegate {
    func capturer(_ capturer: EngineVideoCapturer, didCapture frame: EngineVideoFrame) { deliver(frame) }
}
#endif

/// The call's microphone (``EngineAudio``), with screen-share sound mixed in.
final class EngineAudioSource: NSObject, Sendable {}

class EngineMediaTrack: NSObject, @unchecked Sendable {
    let trackId: String
    let kind: String
    private let status = Mutex((enabled: true, state: EngineMediaTrackState.live))

    fileprivate init(trackId: String, kind: String) {
        self.trackId = trackId
        self.kind = kind
    }

    /// False mutes the track: black pictures or silence are sent, and nothing received
    /// is shown or played.
    var isEnabled: Bool {
        get { status.withLock { $0.enabled } }
        set { status.withLock { $0.enabled = newValue } }
    }

    var readyState: EngineMediaTrackState { status.withLock { $0.state } }

    /// Nothing comes from the track any more.
    func end() { status.withLock { $0.state = .ended } }
}

final class EngineAudioTrack: EngineMediaTrack, @unchecked Sendable {
    init(trackId: String) { super.init(trackId: trackId, kind: kEngineMediaTrackKindAudio) }
}

final class EngineVideoTrack: EngineMediaTrack, @unchecked Sendable {
    private let source: EngineVideoSource?
    private let renderers: Mutex<[any EngineVideoRenderer]>
    private let senders = Mutex<[ObjectIdentifier: @Sendable (EngineVideoFrame) -> Void]>([:])

#if os(Android)
    /// The track as the Kotlin views know it: they show the pictures it is given.
    let surface: AndroidVideoSurface
#endif

    /// `source` is nil for a track the peer sends.
    init(trackId: String, source: EngineVideoSource? = nil) {
        self.source = source
#if os(Android)
        surface = AndroidVideoSurface(trackId: trackId)
        renderers = Mutex([surface])
#else
        renderers = Mutex([])
#endif
        super.init(trackId: trackId, kind: kEngineMediaTrackKindVideo)
        source?.add(self)
    }

    deinit { source?.remove(ObjectIdentifier(self)) }

    /// The track shows this device's screen.
    var isScreen: Bool { source?.isScreen == true }

    func add(_ renderer: any EngineVideoRenderer) {
        renderers.withLock { list in
            if !list.contains(where: { $0 === renderer }) { list.append(renderer) }
        }
    }

    func remove(_ renderer: any EngineVideoRenderer) {
        renderers.withLock { list in list.removeAll { $0 === renderer } }
    }

    override func end() {
        super.end()
#if os(Android)
        surface.end()
#endif
    }

    fileprivate func setOutput(for sender: EngineMediaSender, _ output: (@Sendable (EngineVideoFrame) -> Void)?) {
        senders.withLock { $0[ObjectIdentifier(sender)] = output }
    }

    fileprivate func deliver(_ frame: EngineVideoFrame) {
        for output in senders.withLock({ Array($0.values) }) { output(frame) }
        guard isEnabled else { return }
        for renderer in renderers.withLock({ $0 }) { renderer.renderFrame(frame) }
    }
}

final class EngineEncodingParameters {
    var isActive = true
    var maxBitrateBps: NSNumber?
    var maxFramerate: NSNumber?
}

/// A copy of a sender's settings: changes count once it is assigned back to `parameters`.
final class EngineSenderParameters {
    var encodings: [EngineEncodingParameters]
    fileprivate init(_ encodings: [EngineEncodingParameters]) { self.encodings = encodings }
}

final class EngineMediaSender: NSObject, @unchecked Sendable {
    private struct Encoding {
        var isActive = true
        var maxBitrate: Int?
        var maxFrameRate: Int?
    }

    private struct State {
        var track: EngineMediaTrack?
        var streamIds: [String] = []
        var encoding = Encoding()
        var pictures: AsyncStream<EngineVideoFrame>.Continuation?
        var pump: Task<Void, Never>?
        var video: VideoTrackSender?
        var saidPictureRefused = false
    }

    /// The name the track goes by in descriptions (`a=msid`). It stays when the track is
    /// replaced.
    let senderId: String
    let cryptor = EngineCryptorSlot(.sender)
    private let kind: EngineMediaKind
    private let state = Mutex(State())

    init(senderId: String, kind: EngineMediaKind) {
        self.senderId = senderId
        self.kind = kind
    }

    deinit {
        state.withLock { $0.pump?.cancel() }
    }

    /// Replaces what is sent, without a negotiation. Nil sends nothing.
    var track: EngineMediaTrack? {
        get { state.withLock { $0.track } }
        set {
            let (old, pictures) = state.withLock { state in
                let old = state.track
                state.track = newValue
                return (old, state.pictures)
            }
            guard old !== newValue else { return }
            (old as? EngineVideoTrack)?.setOutput(for: self, nil)
            connect(newValue, to: pictures)
        }
    }

    var streamIds: [String] {
        get { state.withLock { $0.streamIds } }
        set { state.withLock { $0.streamIds = newValue } }
    }

    var parameters: EngineSenderParameters {
        get {
            let encoding = state.withLock { $0.encoding }
            let copy = EngineEncodingParameters()
            copy.isActive = encoding.isActive
            copy.maxBitrateBps = encoding.maxBitrate.map { NSNumber(value: $0) }
            copy.maxFramerate = encoding.maxFrameRate.map { NSNumber(value: $0) }
            return EngineSenderParameters([copy])
        }
        set {
            guard let new = newValue.encodings.first else { return }
            state.withLock {
                $0.encoding = Encoding(isActive: new.isActive, maxBitrate: new.maxBitrateBps?.intValue,
                                       maxFrameRate: new.maxFramerate?.intValue)
            }
        }
    }

    /// Pictures encoded so far.
    var framesEncoded: Int {
        get async { await state.withLock { $0.video }?.framesEncoded ?? 0 }
    }

    /// Starts sending the track on `transceiver`, whenever the negotiated direction lets it.
    func attach(_ transceiver: Transceiver) {
        cryptor.attach(transceiver)
        switch kind {
        case .video:
            // One picture waits at most: an encoder that falls behind skips pictures.
            let (stream, pictures) = AsyncStream.makeStream(of: EngineVideoFrame.self, bufferingPolicy: .bufferingNewest(1))
            let video = VideoTrackSender(transceiver: transceiver, codecs: PlatformCodecs.self)
            let pump = Task { [weak self] in
                for await frame in stream {
                    await self?.send(frame, with: video, on: transceiver)
                }
                await video.stop()
            }
            let track = state.withLock { state in
                state.pictures = pictures
                state.video = video
                state.pump = pump
                return state.track
            }
            connect(track, to: pictures)
        case .audio:
            let microphone = EngineAudio.shared.microphone()
            let audio = AudioTrackSender(transceiver: transceiver, codecs: PlatformCodecs.self)
            let pump = Task { [weak self] in
                for await sound in microphone {
                    await self?.send(sound, with: audio, on: transceiver)
                }
            }
            state.withLock { $0.pump = pump }
        }
    }

    /// Stops sending for good.
    func detach() {
        let (pump, pictures) = state.withLock { ($0.pump, $0.pictures) }
        (track as? EngineVideoTrack)?.setOutput(for: self, nil)
        pictures?.finish()
        pump?.cancel()
    }

    private func connect(_ track: EngineMediaTrack?, to pictures: AsyncStream<EngineVideoFrame>.Continuation?) {
        guard let pictures, let track = track as? EngineVideoTrack else { return }
        track.setOutput(for: self) { pictures.yield($0) }
    }

    private func send(_ frame: EngineVideoFrame, with video: VideoTrackSender, on transceiver: Transceiver) async {
        let (track, encoding) = state.withLock { ($0.track, $0.encoding) }
        guard let track, encoding.isActive, await transceiver.sends, var picture = frame.encoderFrame else { return }
        // H.264 encoders refuse a picture with an odd side: its last row or column is left out.
        picture.width &= ~1
        picture.height &= ~1
        await video.setEnabled(track.isEnabled)
        // A camera's pictures take the size their bitrate carries (0); a screen's text must
        // stay readable.
        try? await video.setLimits(maxBitrate: encoding.maxBitrate, maxFramesPerSecond: encoding.maxFrameRate,
                                   scaleResolutionDownBy: (track as? EngineVideoTrack)?.isScreen == true ? 1 : 0)
        do {
            _ = try await video.send(picture)
        } catch {
            // Said once for each sender: a refused picture otherwise leaves no trace.
            let isFirst = state.withLock { state in
                defer { state.saidPictureRefused = true }
                return !state.saidPictureRefused
            }
            if isFirst {
                Logger(label: "[SwiftRTC]", factory: { NeedleTailLogHandler(label: $0) })
                    .warning("Picture not sent", metadata: ["size": "\(picture.width)x\(picture.height)", "error": "\(error)"])
            }
        }
    }

    private func send(_ sound: AudioFrame, with audio: AudioTrackSender, on transceiver: Transceiver) async {
        let (track, encoding) = state.withLock { ($0.track, $0.encoding) }
        guard let track, encoding.isActive, await transceiver.sends else { return }
        await audio.setEnabled(track.isEnabled)
        _ = try? await audio.send(sound)
    }
}

extension Transceiver {
    fileprivate var sends: Bool {
        get async {
            let direction = await currentDirection
            return direction == .sendrecv || direction == .sendonly
        }
    }
}

final class EngineMediaReceiver: NSObject, @unchecked Sendable {
    let receiverId: String
    let track: EngineMediaTrack?
    let cryptor = EngineCryptorSlot(.receiver)
    private let pump = Mutex<Task<Void, Never>?>(nil)
    private let decoded = Mutex(0)

    init(receiverId: String, kind: EngineMediaKind) {
        self.receiverId = receiverId
        track = kind == .audio ? EngineAudioTrack(trackId: receiverId) : EngineVideoTrack(trackId: receiverId)
    }

    deinit {
        pump.withLock { $0?.cancel() }
    }

    /// Pictures decoded so far.
    var framesDecoded: Int { decoded.withLock { $0 } }

    /// Starts decoding what `transceiver` receives. `playout` keeps the connection's sound
    /// and pictures together.
    func attach(_ transceiver: Transceiver, playout: Playout) {
        cryptor.attach(transceiver)
        let task: Task<Void, Never>
        if let track = track as? EngineVideoTrack {
            let pictures = VideoTrackReceiver(transceiver: transceiver, codecs: PlatformCodecs.self, playout: playout)
            task = Task { [weak self, weak track] in
                for await picture in pictures.frames {
                    guard let track, let frame = EngineVideoFrame(decoded: picture) else { continue }
                    self?.decoded.withLock { $0 += 1 }
                    track.deliver(frame)
                }
            }
        } else {
            let player = EngineAudio.shared.makePlayer()
            let sound = AudioTrackReceiver(transceiver: transceiver, codecs: PlatformCodecs.self, playout: playout)
            task = Task { [weak track] in
                for await frame in sound.frames where track?.isEnabled == true {
                    player.play(frame)
                }
            }
        }
        pump.withLock { $0 = task }
    }

    /// Stops decoding for good.
    func detach() {
        pump.withLock { $0?.cancel() }
        track?.end()
    }
}

final class EngineMediaTransceiverOptions {
    var direction = EngineMediaDirection.sendRecv
    var streamIds: [String] = []
}

final class EngineMediaTransceiver: NSObject, @unchecked Sendable {
    struct State {
        var mid = ""
        var direction: EngineMediaDirection
        /// SwiftRTC's side of this transceiver, from the first negotiation it takes part in.
        var engine: Transceiver?
        /// The peer's last description has it sending here.
        var isReceiving = false
        var hasSent = false
    }

    let mediaType: EngineMediaKind
    let sender: EngineMediaSender
    let receiver: EngineMediaReceiver
    /// Made for a track (`EnginePeerConnection.add`), so a peer's offer may take it (RFC 8829
    /// section 5.10). One made with `addTransceiver` waits for this side's offer.
    let isForTrack: Bool
    let state: Mutex<State>

    init(mediaType: EngineMediaKind, direction: EngineMediaDirection, senderId: String, receiverId: String, isForTrack: Bool) {
        self.mediaType = mediaType
        self.isForTrack = isForTrack
        sender = EngineMediaSender(senderId: senderId, kind: mediaType)
        receiver = EngineMediaReceiver(receiverId: receiverId, kind: mediaType)
        state = Mutex(State(direction: direction))
    }

    /// Empty until negotiated.
    var mid: String { state.withLock { $0.mid } }
    var direction: EngineMediaDirection { state.withLock { $0.direction } }

    /// Takes effect with the next negotiation.
    func setDirection(_ direction: EngineMediaDirection) {
        state.withLock { $0.direction = direction }
    }
}
