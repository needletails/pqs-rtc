//
//  KeyManager.swift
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
import Crypto
import DoubleRatchetKit
import NeedleTailLogger

/// In-memory cache for identities and one-time keys used by `RTCSession`.
///
/// This actor intentionally does not persist keys to disk. All cached material is cleared when
/// the process exits or when ``clearAll()`` is called.
public actor KeyManager: SessionIdentityDelegate {

    private var connectionLocalIdentity: ConnectionLocalIdentity?

    /// M4: every alias key shares one boxed identity so a ratchet update writes once and
    /// all aliases observe the same state. Per-alias struct copies previously drifted and
    /// re-wrote ~16 entries per ratchet step (identity churn that never settled).
    private final class IdentityBox {
        var identity: ConnectionSessionIdentity
        init(_ identity: ConnectionSessionIdentity) { self.identity = identity }
    }

    private var connectionIdentities: [String: IdentityBox] = [:]
    
    /// Temporary storage for ciphertext received before a recipient identity exists.
    private var pendingCiphertext: [String: Data] = [:]

    private var oneTimeKeys: [UUID: X25519PrivateKey] = [:]
    
    private let dbsk = SymmetricKey(size: .bits256)
    
    /// Logger for key store operations.
    private let logger: NeedleTailLogger
    
    private let crypto = NeedleTailCrypto()

    public init(logger: NeedleTailLogger = NeedleTailLogger("[CallKeyStore]")) {
        self.logger = logger
    }
    
    // MARK: - SessionIdentityDelegate
    
    public func updateSessionIdentity(_ identity: DoubleRatchetKit.SessionIdentity) async throws {
        var updatedBoxes = Set<ObjectIdentifier>()
        for (connectionId, box) in connectionIdentities {
            guard box.identity.sessionIdentity.id == identity.id || connectionId == identity.id.uuidString else { continue }
            guard updatedBoxes.insert(ObjectIdentifier(box)).inserted else { continue }
            box.identity.sessionIdentity = identity
        }

        if !updatedBoxes.isEmpty {
            logger.log(level: .debug, message: "Updated session identity: \(identity.id) for \(updatedBoxes.count) cached identity(ies)")
            return
        }

        // Ratchet can emit a late identity update after `removeConnectionIdentity` / `clearAll` during
        // hangup; persisting it would be meaningless, so treat as expected teardown noise (not an error).
        logger.log(
            level: .info,
            message: "Skipping session identity update (no cached connection): \(identity.id)"
        )
    }
    
    public func fetchOneTimePrivateKey(_ id: UUID?) async throws -> DoubleRatchetKit.X25519PrivateKey? {
        guard let id else {
            return nil
        }
        return oneTimeKeys[id]
    }
    
    public func updateOneTimeKey(remove id: UUID) async {
        oneTimeKeys.removeValue(forKey: id)
    }
    
    // MARK: - Additional Convenience Methods
    
    /// Stores a one-time private key.
    /// - Parameters:
    ///   - key: The one-time private key
    ///   - id: The key ID
    public func storeOneTimeKey(_ key: X25519PrivateKey, id: UUID) {
        oneTimeKeys[id] = key
    }
    
    /// Removes a session identity.
    /// - Parameter id: The session identity ID
    public func removeSessionIdentity(_ id: UUID) {
        connectionIdentities = connectionIdentities.filter { $0.value.identity.sessionIdentity.id != id }
        logger.log(level: .info, message: "Removed session identity: \(id)")
    }
    
    /// Removes a connection identity and any pending ciphertext for a given `connectionId`.
    /// - Parameter connectionId: The connection ID associated with the identity
    public func removeConnectionIdentity(connectionId: String) {
        for key in identityLookupKeys(for: connectionId) {
            connectionIdentities.removeValue(forKey: key)
            pendingCiphertext.removeValue(forKey: key)
        }
        logger.log(level: .info, message: "Removed connection identity and pending ciphertext for connectionId: \(connectionId)")
    }
    
    /// Removes all cached data.
    public func clearAll() {
        connectionLocalIdentity = nil
        connectionIdentities.removeAll()
        pendingCiphertext.removeAll()
        oneTimeKeys.removeAll()
        logger.log(level: .info, message: "Cleared all cached data: \(sessionIdentityCount()) session identities")
    }
    
    /// Returns the number of cached session identities.
    public func sessionIdentityCount() -> Int {
        return connectionIdentities.count
    }
    
    /// Returns the number of cached one-time keys.
    public func oneTimeKeyCount() -> Int {
        oneTimeKeys.count
    }
    
    // MARK: - CallKeyBundleStore
    public func fetchCallKeyBundle() throws -> ConnectionLocalIdentity {
        guard let connectionIdentity = connectionLocalIdentity else {
            throw RTCSessionError.invalidConfiguration("Missing local connection identity")
        }
        return connectionIdentity
    }
    
    public func removeCallKeyBundle() {
        connectionLocalIdentity = nil
    }
    
    /// Retrieves a session identity by id.
    /// - Parameter id: The session identity ID
    /// - Returns: The session identity if found, nil otherwise
    public func fetchConnectionIdentity(connection id: String) throws -> ConnectionSessionIdentity {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        for key in identityLookupKeys(for: trimmed) {
            if let box = connectionIdentities[key] {
                return box.identity
            }
        }

        throw RTCSessionError.invalidConfiguration("Missing connection identity for ID: \(trimmed)")
    }

    public func fetchConnectionIdentity(_ id: UUID) -> ConnectionSessionIdentity? {
        (connectionIdentities[id.uuidString] ?? connectionIdentities.first { $0.value.identity.sessionIdentity.id == id }?.value)?.identity
    }

    public func fetchConnectionIdentityByConnectionId(_ connectionId: String) -> ConnectionSessionIdentity? {
        try? fetchConnectionIdentity(connection: connectionId)
    }

    public func fetchSessionIdentity(_ id: UUID) -> SessionIdentity? {
        fetchConnectionIdentity(id)?.sessionIdentity
    }
    
    /// Stores ciphertext for a connection identity.
    ///
    /// If the identity has not been created yet, the ciphertext is stored in a pending cache and
    /// will be attached when ``createRecipientIdentity(connectionId:props:)`` is called.
    /// - Parameters:
    ///   - connectionId: The connection ID
    ///   - ciphertext: The ciphertext to store
    public func storeCiphertext(connectionId: String, ciphertext: Data) {
        if let identityKey = identityLookupKeys(for: connectionId).first(where: { connectionIdentities[$0] != nil }),
           let box = connectionIdentities[identityKey] {
            // All aliases share the box, so one write is visible to every lookup key.
            box.identity.ciphertext = ciphertext
            logger.log(level: .info, message: "Stored ciphertext for connection: \(connectionId)")
        } else {
            // Store temporarily until identity is created
            pendingCiphertext[connectionId] = ciphertext
            logger.log(level: .info, message: "Stored ciphertext temporarily for connection: \(connectionId) (identity not yet created)")
        }
    }
    
    /// Retrieves ciphertext for a connection identity.
    /// - Parameter connectionId: The connection ID
    /// - Returns: The stored ciphertext, if any (checks both identity and pending storage)
    public func fetchCiphertext(connectionId: String) -> Data? {
        // First check if identity exists and has ciphertext
        for key in identityLookupKeys(for: connectionId) {
            if let box = connectionIdentities[key], let ciphertext = box.identity.ciphertext {
                return ciphertext
            }
        }
        // Otherwise check pending storage
        return identityLookupKeys(for: connectionId).compactMap { pendingCiphertext[$0] }.first
    }
    
    // MARK: - CallKeyBundleProvider
    /// Generates and caches a new local sender identity bundle.
    ///
    /// This creates long-term, one-time, signing, and ML-KEM keys needed to bootstrap
    /// pairwise PQXDH + Double Ratchet sessions.
    public func generateSenderIdentity(
        connectionId: String,
        secretName: String
    ) async throws -> ConnectionLocalIdentity {
        
        let ltpk = crypto.generateCurve25519PrivateKey()
        let otpk = crypto.generateCurve25519PrivateKey()
        let spk = crypto.generateCurve25519SigningPrivateKey()
        let kem = try crypto.generateMLKem1024PrivateKey()
        
        let ltpkId = UUID()
        let otpkId = UUID()
        let kemId = UUID()
        
        // Store the one-time private key so DoubleRatchetKit delegate hydration
        // (`fetchOneTimePrivateKey(header.oneTimeKeyId)`) can resolve it after the in-state copy
        // is consumed; without this the dictionary is always empty and the first inbound message
        // of a re-handshake fails to decrypt (BoringSSL CIPHER BAD_DECRYPT).
        let oneTimeKey = try X25519PrivateKey(id: otpkId, otpk.rawRepresentation)
        storeOneTimeKey(oneTimeKey, id: otpkId)
        
        let localKeys = LocalKeys(
            longTerm: try X25519PrivateKey(id: ltpkId, ltpk.rawRepresentation),
            oneTime: oneTimeKey,
            mlKEM: try MLKEMPrivateKey(id: kemId, kem.encode()))
        
        // Create session identity. UUID room ids keep their exact UUID. Human-friendly room
        // stems derive a stable UUID payload for ratchet compatibility.
        let normalizedConnectionId = normalizedSessionConnectionId(connectionId)
        guard !normalizedConnectionId.isEmpty else {
            throw RTCSessionError.invalidConfiguration("Invalid empty connectionId")
        }
        let sessionId = normalizedConnectionId.stableUUIDConnectionId
        let sessionIdentity: SessionIdentity
        
            // Create a placeholder SessionIdentity (will be updated when recipient keys are received)
            // For now, use self's public keys as placeholder
        let props = SessionIdentity.UnwrappedProps(
            secretName: secretName,
            deviceId: UUID(),
            sessionContextId: 0,
            longTermPublicKey: ltpk.publicKey.rawRepresentation,
            signingPublicKey: spk.publicKey.rawRepresentation,
            // Important: preserve key IDs so the receiver can fetch the matching private one-time keys
            // when a header indicates `oneTimeKeyId` / `mlKEMOneTimeKeyId`.
            mlKEMPublicKey: try MLKEMPublicKey(id: kemId, kem.publicKey.rawRepresentation),
            oneTimePublicKey: try X25519PublicKey(id: otpkId, otpk.publicKey.rawRepresentation),
            deviceName: "\(secretName)-rtc",
            isMasterDevice: true)
        
            sessionIdentity = try SessionIdentity(
                id: sessionId,
                props: props,
                symmetricKey: dbsk)
        
        let identity = ConnectionLocalIdentity(
            connectionId: connectionId,
            localKeys: localKeys,
            symmetricKey: dbsk,
            sessionIdentity: sessionIdentity)
        
        // Store the bundle
        connectionLocalIdentity = identity
        
        return identity
    }
    
    /// Creates and stores a recipient identity for a peer.
    ///
    /// If ciphertext arrived before the identity existed, it is attached to the newly created
    /// identity. If an identity already exists for an equivalent connection-id alias, its stored
    /// ciphertext is preserved while the props are replaced.
    ///
    /// That overwrite behavior is intentional for SFU calls: the first identity can be a
    /// provisional room/SFU bootstrap identity, and a later `call_cipher` carries the concrete
    /// peer frame identity that must become authoritative before media keys are derived.
    public func createRecipientIdentity(
        connectionId: String,
        props: SessionIdentity.UnwrappedProps
    ) async throws -> ConnectionSessionIdentity {
        
        // Match sender identity derivation for all supported wrappers.
        let normalizedConnectionId = normalizedSessionConnectionId(connectionId)
        guard !normalizedConnectionId.isEmpty else {
            throw RTCSessionError.invalidConfiguration("Invalid empty connectionId")
        }
        let sessionId = normalizedConnectionId.stableUUIDConnectionId
        let lookupKeys = identityLookupKeys(for: connectionId)
        let existingCiphertext = lookupKeys.compactMap { key -> Data? in
            if let ciphertext = connectionIdentities[key]?.identity.ciphertext {
                return ciphertext
            }
            return pendingCiphertext[key]
        }.first

        var identity = ConnectionSessionIdentity(
            connectionId: connectionId,
            symmetricKey: dbsk,
            sessionIdentity: try SessionIdentity(
                id: sessionId,
                props: props,
                symmetricKey: dbsk))

        if let existingCiphertext {
            identity.ciphertext = existingCiphertext
            for key in lookupKeys {
                pendingCiphertext.removeValue(forKey: key)
            }
            logger.log(level: .info, message: "Attached pending ciphertext to newly created identity for connection: \(connectionId)")
        }

        let box = IdentityBox(identity)
        for key in lookupKeys {
            connectionIdentities[key] = box
        }
        logger.log(level: .info, message: "Created new recipient identity \(identity) on connection identity \(connectionId)")
        return identity
    }

    /// Creates and stores the SFU signaling identity for one participant device in one room.
    ///
    /// SwiftSFU keys encrypted signaling ratchets by `(roomId, deviceId, callId)` so a reconnect or
    /// a later call cannot accidentally reuse an old chain for the same device. The SDK still looks
    /// up outbound SFU signaling by the room/shared communication id, so this stores the same
    /// identity under the server-compatible composite key plus room aliases.
    func createSFUSignalingRecipientIdentity(
        roomId: String,
        deviceId: UUID,
        sessionContext: String?,
        props: SessionIdentity.UnwrappedProps,
        aliases: [String] = []
    ) async throws -> ConnectionSessionIdentity {
        let normalizedRoomId = normalizedSessionConnectionId(roomId)
        guard !normalizedRoomId.isEmpty else {
            throw RTCSessionError.invalidConfiguration("Invalid empty roomId")
        }

        let compositeConnectionId = "\(normalizedRoomId)|\(deviceId.uuidString)"
        let sessionId = compositeSFUSignalingSessionId(
            normalizedRoomId: normalizedRoomId,
            deviceId: deviceId,
            sessionContext: sessionContext)

        var remoteProps = props
        if remoteProps.hasRatchetState {
            remoteProps.clearRatchetState()
            logger.log(level: .warning, message: "Dropping imported ratchet state from SFU recipient identity for key=\(compositeConnectionId)")
        }

        let lookupKeys = sfuSignalingIdentityLookupKeys(
            roomId: roomId,
            compositeConnectionId: compositeConnectionId,
            aliases: aliases)
        let existingCiphertext = lookupKeys.compactMap { key -> Data? in
            if let ciphertext = connectionIdentities[key]?.identity.ciphertext {
                return ciphertext
            }
            return pendingCiphertext[key]
        }.first

        var identity = ConnectionSessionIdentity(
            connectionId: compositeConnectionId,
            symmetricKey: dbsk,
            sessionIdentity: try SessionIdentity(
                id: sessionId,
                props: remoteProps,
                symmetricKey: dbsk))

        if let existingCiphertext {
            identity.ciphertext = existingCiphertext
            for key in lookupKeys {
                pendingCiphertext.removeValue(forKey: key)
            }
            logger.log(level: .info, message: "Attached pending ciphertext to newly created SFU identity for key=\(compositeConnectionId)")
        }

        let box = IdentityBox(identity)
        for key in lookupKeys {
            connectionIdentities[key] = box
        }
        logger.log(level: .info, message: "Created new SFU signaling recipient identity \(identity) on connection identity \(compositeConnectionId) with sessionId: \(sessionId) sessionContext=\(sessionContext ?? "<none>")")
        return identity
    }

    private func normalizedSessionConnectionId(_ id: String) -> String {
        id.trimmingCharacters(in: .whitespacesAndNewlines).normalizedUUIDConnectionId.lowercased()
    }

    private func compositeSFUSignalingSessionId(
        normalizedRoomId: String,
        deviceId: UUID,
        sessionContext: String?
    ) -> UUID {
        let normalizedContext = sessionContext?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let base = "\(normalizedRoomId)|\(deviceId.uuidString)"
        let input = normalizedContext?.isEmpty == false
            ? "\(base)|\(normalizedContext!)"
            : base
        let digest = SHA256.hash(data: Data(input.utf8))
        let bytes = Array(digest)
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private func sfuSignalingIdentityLookupKeys(
        roomId: String,
        compositeConnectionId: String,
        aliases: [String]
    ) -> [String] {
        var keys: [String] = []
        func append(_ key: String) {
            guard !key.isEmpty, !keys.contains(key) else { return }
            keys.append(key)
        }

        for candidate in [roomId, compositeConnectionId] + aliases {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            for key in identityLookupKeys(for: trimmed) {
                append(key)
            }
        }
        return keys
    }

    private func identityLookupKeys(for id: String) -> [String] {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let noChannelPrefix = trimmed.normalizedConnectionId
        let normalized = normalizedSessionConnectionId(trimmed)
        let sessionId = normalized.stableUUIDConnectionId

        var keys: [String] = []
        func append(_ key: String) {
            guard !key.isEmpty, !keys.contains(key) else { return }
            keys.append(key)
        }

        append(trimmed)
        append(trimmed.lowercased())
        append(trimmed.uppercased())
        append(noChannelPrefix)
        append(noChannelPrefix.lowercased())
        append(noChannelPrefix.uppercased())
        append("#\(noChannelPrefix)")
        append("#\(noChannelPrefix.lowercased())")
        append("#\(noChannelPrefix.uppercased())")
        append(normalized)
        append("#\(normalized)")
        append("conf-\(normalized)")
        append("#conf-\(normalized)")
        append(sessionId.uuidString)
        append(sessionId.uuidString.lowercased())
        return keys
    }
}
