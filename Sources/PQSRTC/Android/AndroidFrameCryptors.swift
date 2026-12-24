//
//  AndroidFrameCryptors.swift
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

/// Who hears of the cryptors' states. They are set once for the life of the session, and
/// outlive every cryptor.
final class AndroidFrameCryptorHandlers: Sendable {
    /// Hears the participant whose camera decrypts.
    let videoReady = Mutex<(@Sendable (String) -> Void)?>(nil)
    /// Hears the cryptor's name ("video-receiver"), the participant and the state.
    let state = Mutex<(@Sendable (String, String, String) -> Void)?>(nil)

    fileprivate func report(_ kind: AndroidFrameCryptors.Kind, _ participantId: String, _ new: EngineFrameCryptorState) {
        if kind == .videoReceiver, new == .ok { videoReady.withLock { $0 }?(participantId) }
        state.withLock { $0 }?(kind.rawValue, participantId, String(describing: new))
    }
}

/// The frame cryptors of the current connection and the keys they use. The caller guards it
/// with its own lock, together with the connection they belong to.
struct AndroidFrameCryptors {
    enum Kind: String {
        case videoSender = "video-sender", audioSender = "audio-sender", screenSender = "screen-sender"
        case videoReceiver = "video-receiver", audioReceiver = "audio-receiver", screenReceiver = "screen-receiver"
    }

    private final class Observer: NSObject, EngineFrameCryptorDelegate {
        let kind: Kind
        let handlers: AndroidFrameCryptorHandlers

        init(_ kind: Kind, _ handlers: AndroidFrameCryptorHandlers) {
            self.kind = kind
            self.handlers = handlers
        }

        func frameCryptor(_ frameCryptor: EngineFrameCryptor, didStateChangeWithParticipantId participantId: String,
                          with stateChanged: EngineFrameCryptorState) {
            handlers.report(kind, participantId, stateChanged)
        }
    }

    private struct Binding {
        let cryptor: EngineFrameCryptor
        let observer: Observer
        var receiver: EngineMediaReceiver?

        func dispose() {
            cryptor.enabled = false
            cryptor.delegate = nil
        }
    }

    private struct ReceiverID: Hashable {
        let kind: Kind
        let participantId: String
    }

    let handlers: AndroidFrameCryptorHandlers
    private let factory = EnginePeerConnectionFactory()
    private(set) var provider: EngineFrameCryptorKeyProvider?
    /// Where each participant's newest key is, by name in lower case; "" in shared mode.
    private var newestIndexes: [String: Int32] = [:]
    private var senders: [Kind: Binding] = [:]
    private var receivers: [ReceiverID: Binding] = [:]

    init(handlers: AndroidFrameCryptorHandlers) { self.handlers = handlers }

    // MARK: Keys

    /// Makes the key provider when there is none, or when the mode changes. The windows and
    /// the ring are those of Apple's (`RTCSession.ensureFrameKeyProviderIfNeeded`).
    mutating func ensureProvider(sharedKeyMode: Bool, ratchetSalt: Data) -> EngineFrameCryptorKeyProvider {
        if let provider, provider.sharedKeyMode == sharedKeyMode { return provider }
        disposeAll()
        newestIndexes = [:]
        let new = EngineFrameCryptorKeyProvider(ratchetSalt: ratchetSalt, ratchetWindowSize: 8, sharedKeyMode: sharedKeyMode,
                                             failureTolerance: 32, keyRingSize: 16)
        provider = new
        return new
    }

    mutating func setSharedKey(_ key: Data, with index: Int32, ratchetSalt: Data) {
        ensureProvider(sharedKeyMode: true, ratchetSalt: ratchetSalt).setSharedKey(key, with: index)
        useNewest(index, of: "")
    }

    mutating func setKey(_ key: Data, with index: Int32, forParticipant participantId: String, ratchetSalt: Data) {
        ensureProvider(sharedKeyMode: false, ratchetSalt: ratchetSalt).setKey(key, with: index, forParticipant: participantId)
        useNewest(index, of: participantId.lowercased())
    }

    /// Senders move to a new key at once: someone who left the call may hold the old one.
    private mutating func useNewest(_ index: Int32, of owner: String) {
        newestIndexes[owner] = index
        for sender in senders.values where self.owner(of: sender.cryptor.participantId) == owner { sender.cryptor.keyIndex = index }
    }

    private func owner(of participantId: String) -> String { provider?.sharedKeyMode == true ? "" : participantId.lowercased() }

    /// Drops the keys of a call that ended. The provider that takes their place is there for
    /// the next call's senders to bind to before its first key comes.
    mutating func resetProvider() {
        guard let old = provider else { return }
        provider = nil
        _ = ensureProvider(sharedKeyMode: old.sharedKeyMode, ratchetSalt: old.ratchetSalt)
    }

    // MARK: Senders

    /// Binds the microphone and the camera. A cryptor that is bound stays: a new one would
    /// let frames out between the two.
    mutating func attachSenders(_ all: [EngineMediaSender], participantId: String) {
        bind(.videoSender, to: all.first(where: \.sendsCamera), participantId)
        bind(.audioSender, to: all.first { $0.track is EngineAudioTrack }, participantId)
    }

    /// Binds the screen's sender, always anew: each share puts a new track on it.
    mutating func attachScreenSender(_ all: [EngineMediaSender], participantId: String, trackId: String?) {
        guard let sender = all.first(where: { trackId == nil ? $0.sendsScreen : $0.track is EngineVideoTrack && $0.track?.trackId == trackId }) else { return }
        disposeScreenSender()
        bind(.screenSender, to: sender, participantId)
    }

    mutating func disposeScreenSender() {
        senders.removeValue(forKey: .screenSender)?.dispose()
    }

    private mutating func bind(_ kind: Kind, to sender: EngineMediaSender?, _ participantId: String) {
        guard senders[kind] == nil, let sender, let provider,
              let cryptor = EngineFrameCryptor(factory: factory, rtpSender: sender, participantId: participantId, algorithm: .aesGcm, keyProvider: provider)
        else { return }
        cryptor.keyIndex = newestIndexes[owner(of: participantId)] ?? 0
        senders[kind] = enable(cryptor, kind)
    }

    // MARK: Receivers

    /// Binds what `participantId` sends: one `kind` ("audio", "video" or "screen"), or every
    /// kind when nil, and one track when its id is given.
    mutating func attachReceivers(_ all: [EngineMediaReceiver], participantId: String, kind: String?, trackId: String?) {
        let kind = kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wanted = all.filter { trackId == nil || $0.track?.trackId == trackId }
        let video = wanted.filter { $0.track is EngineVideoTrack }
        if kind == nil || kind == "video" {
            bind(.videoReceiver, to: video.first { !$0.hasScreenName }, participantId)
        }
        if kind == nil || kind == "screen" {
            bind(.screenReceiver, to: video.first { kind != nil || $0.hasScreenName }, participantId)
        }
        if kind == nil || kind == "audio" {
            bind(.audioReceiver, to: wanted.first { $0.track is EngineAudioTrack }, participantId)
        }
    }

    private mutating func bind(_ kind: Kind, to receiver: EngineMediaReceiver?, _ participantId: String) {
        guard let receiver, let track = receiver.track, let provider else { return }
        let id = ReceiverID(kind: kind, participantId: participantId)
        if receivers[id]?.receiver !== receiver {
            receivers.removeValue(forKey: id)?.dispose()
            if let cryptor = EngineFrameCryptor(factory: factory, rtpReceiver: receiver, participantId: participantId, algorithm: .aesGcm, keyProvider: provider) {
                receivers[id] = enable(cryptor, kind)
                receivers[id]?.receiver = receiver
            }
        }
        if kind == .audioReceiver { track.isEnabled = true }
    }

    func hasAudioReceiver(for participantId: String) -> Bool {
        receivers.keys.contains { $0.kind == .audioReceiver && $0.participantId.caseInsensitiveCompare(participantId) == .orderedSame }
    }

    mutating func disposeReceivers(for participantId: String) {
        for id in receivers.keys where id.participantId.caseInsensitiveCompare(participantId) == .orderedSame {
            receivers.removeValue(forKey: id)?.dispose()
        }
    }

    /// Sound is noise until its cryptor is bound, which can be well after it arrives: it
    /// stays silent until then. Without keys it is not encrypted, and plays at once.
    func holdUntilAttached(_ receiver: EngineMediaReceiver) {
        guard provider != nil, let track = receiver.track, !receivers.values.contains(where: { $0.receiver === receiver }) else { return }
        track.isEnabled = false
    }

    /// Unbinds everything. The keys stay.
    mutating func disposeAll() {
        for binding in Array(senders.values) + Array(receivers.values) { binding.dispose() }
        senders = [:]
        receivers = [:]
    }

    private func enable(_ cryptor: EngineFrameCryptor, _ kind: Kind) -> Binding {
        let observer = Observer(kind, handlers)
        cryptor.delegate = observer
        cryptor.enabled = true
        return Binding(cryptor: cryptor, observer: observer)
    }
}

extension EngineMediaSender {
    /// The screen's track goes by "screen_…".
    var sendsScreen: Bool { (track as? EngineVideoTrack)?.trackId.hasPrefix("screen_") == true }
    var sendsCamera: Bool { track is EngineVideoTrack && !sendsScreen }
}

extension EngineMediaReceiver {
    fileprivate var hasScreenName: Bool { track?.trackId.hasPrefix("screen_") == true }
}
#endif
