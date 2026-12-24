//
//  EngineFrameCryptor.swift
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

import CryptoExtras
import Foundation
import Synchronization
import SwiftRTC

// Frame encryption: SwiftRTC's SFrame cryptors (RFC 9605) under the names `RTCSession` uses.

enum EngineFrameCryptorState: Int, Sendable {
    case new, ok, encryptionFailed, decryptionFailed, missingKey, keyRatcheted, internalError

    fileprivate init(_ state: FrameCryptor.State) {
        self = switch state {
        case .new: .new
        case .ok: .ok
        case .missingKey: .missingKey
        case .encryptionFailed: .encryptionFailed
        case .decryptionFailed: .decryptionFailed
        case .internalError: .internalError
        }
    }
}

enum EngineCryptorAlgorithm: Sendable {
    case aesGcm
}

protocol EngineFrameCryptorDelegate: AnyObject, Sendable {
    func frameCryptor(_ frameCryptor: EngineFrameCryptor, didStateChangeWithParticipantId participantId: String, with stateChanged: EngineFrameCryptorState)
}

/// The frame keys of a call: a ring of numbered keys per participant, and a shared one.
final class EngineFrameCryptorKeyProvider: Sendable {
    /// What every connection and cryptor of a call seals with.
    static let cipherSuite = SFrameCipherSuite.aes256GCMSHA512

    let ratchetSalt: Data
    let sharedKeyMode: Bool
    fileprivate let engine: FrameKeyProvider

    init(ratchetSalt: Data, ratchetWindowSize: Int32, sharedKeyMode: Bool, failureTolerance: Int32, keyRingSize: Int32) {
        precondition(keyRingSize == FrameKeyProvider.slotCount)
        self.ratchetSalt = ratchetSalt
        self.sharedKeyMode = sharedKeyMode
        // It throws only for a suite this build lacks, and AES-256-GCM is in every build. The salt
        // is for phones on 1.x, whose frames Google WebRTC's frame cryptor seals.
        engine = try! FrameKeyProvider(mode: sharedKeyMode ? .shared : .perParticipant, cipherSuite: Self.cipherSuite,
                                       failureTolerance: Int(failureTolerance), libwebrtcSalt: Array(ratchetSalt))
    }

    private func slot(_ index: Int32) -> Int { Int(index) % FrameKeyProvider.slotCount }

    /// A key shorter than 16 bytes is not taken: cryptors then report that it is missing.
    func setSharedKey(_ key: Data, with index: Int32) {
        try? engine.setSharedKey(Array(key), slot: slot(index))
    }

    /// As `setSharedKey` for one participant's key.
    func setKey(_ key: Data, with index: Int32, forParticipant participantId: String) {
        try? engine.setKey(Array(key), slot: slot(index), participant: participantId)
    }

    /// Replaces a key with the one derived from it, and returns that. Empty when there is
    /// no such key.
    func ratchetSharedKey(_ index: Int32) -> Data {
        guard let next = ratcheted(exportSharedKey(index)) else { return Data() }
        setSharedKey(next, with: index)
        return next
    }

    /// As `ratchetSharedKey` for one participant's key.
    func ratchetKey(_ participantId: String, with index: Int32) -> Data {
        guard let next = ratcheted(exportKey(participantId, with: index)) else { return Data() }
        setKey(next, with: index, forParticipant: participantId)
        return next
    }

    /// PBKDF2 with HMAC-SHA-256 and the ratchet salt, 100,000 rounds, 32 bytes.
    private func ratcheted(_ key: Data) -> Data? {
        guard !key.isEmpty else { return nil }
        let next = try? KDF.Insecure.PBKDF2.deriveKey(from: key, salt: ratchetSalt, using: .sha256, outputByteCount: 32,
                                                      unsafeUncheckedRounds: 100_000)
        return next?.withUnsafeBytes { Data($0) }
    }

    /// Empty when there is no such key.
    func exportSharedKey(_ index: Int32) -> Data { Data(engine.exportSharedKey(slot: slot(index)) ?? []) }

    /// Empty when there is no such key.
    func exportKey(_ participantId: String, with index: Int32) -> Data {
        Data(engine.exportKey(slot: slot(index), participant: participantId) ?? [])
    }
}

/// Seals what one sender sends, or opens what one receiver receives, with a participant's
/// keys. A new one on the same sender or receiver takes the place of the old.
final class EngineFrameCryptor: NSObject, @unchecked Sendable {
    let participantId: String
    private let engine: FrameCryptor
    private let observed = Mutex((delegate: WeakDelegate(), reports: Task<Void, Never>?.none))

    private struct WeakDelegate {
        weak var value: (any EngineFrameCryptorDelegate)?
    }

    convenience init?(factory: EnginePeerConnectionFactory, rtpSender: EngineMediaSender, participantId: String,
                      algorithm: EngineCryptorAlgorithm, keyProvider: EngineFrameCryptorKeyProvider) {
        self.init(.sender, participantId, keyProvider)
        rtpSender.cryptor.set(engine)
    }

    convenience init?(factory: EnginePeerConnectionFactory, rtpReceiver: EngineMediaReceiver, participantId: String,
                      algorithm: EngineCryptorAlgorithm, keyProvider: EngineFrameCryptorKeyProvider) {
        self.init(.receiver, participantId, keyProvider)
        rtpReceiver.cryptor.set(engine)
    }

    private init(_ side: FrameCryptor.Side, _ participantId: String, _ keyProvider: EngineFrameCryptorKeyProvider) {
        self.participantId = participantId
        engine = FrameCryptor(side, participant: participantId, keyProvider: keyProvider.engine, isEnabled: false)
        super.init()
        let changes = engine.stateChanges
        let reports = Task { [weak self] in
            for await state in changes {
                guard let self else { return }
                self.delegate?.frameCryptor(self, didStateChangeWithParticipantId: participantId, with: EngineFrameCryptorState(state))
            }
        }
        observed.withLock { $0.reports = reports }
    }

    deinit { observed.withLock { $0.reports?.cancel() } }

    var delegate: (any EngineFrameCryptorDelegate)? {
        get { observed.withLock { $0.delegate.value } }
        set { observed.withLock { $0.delegate.value = newValue } }
    }

    /// The key a sender seals with. Frames tell a receiver which one to open them with.
    var keyIndex: Int32 {
        get { Int32(engine.keySlot) }
        set { engine.keySlot = Int(newValue) }
    }

    /// Once turning it off returns, no more frames are sealed or opened.
    var enabled: Bool {
        get { engine.isEnabled }
        set { engine.isEnabled = newValue }
    }
}

/// A sender's or receiver's cryptor. It can be bound before the negotiation gives the side
/// its transceiver.
final class EngineCryptorSlot: Sendable {
    private let side: FrameCryptor.Side
    private let state = Mutex((cryptor: FrameCryptor?.none, transceiver: Transceiver?.none))

    init(_ side: FrameCryptor.Side) { self.side = side }

    var current: FrameCryptor? { state.withLock { $0.cryptor } }

    func set(_ cryptor: FrameCryptor) {
        state.withLock {
            $0.cryptor = cryptor
            install($0)
        }
    }

    func attach(_ transceiver: Transceiver) {
        state.withLock {
            $0.transceiver = transceiver
            install($0)
        }
    }

    private func install(_ state: (cryptor: FrameCryptor?, transceiver: Transceiver?)) {
        guard let cryptor = state.cryptor else { return }
        switch side {
        case .sender: state.transceiver?.senderCryptor = cryptor
        case .receiver: state.transceiver?.receiverCryptor = cryptor
        }
    }
}
