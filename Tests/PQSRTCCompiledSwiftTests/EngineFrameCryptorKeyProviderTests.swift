import Foundation
import Testing
@testable import PQSRTC

#if !os(Android)
struct EngineFrameCryptorKeyProviderTests {
    private let provider = EngineFrameCryptorKeyProvider(
        ratchetSalt: Data("salt-for-test".utf8), ratchetWindowSize: 8, sharedKeyMode: false, failureTolerance: 32, keyRingSize: 16)
    private let key = Data(repeating: 7, count: 32)
    /// What Google WebRTC M144's key provider returns for the same salt and key.
    private let next = "f0c82ca707ece1398c390a402b41620b07fed4bdb1810758206dc7053ed5f59f"

    @Test("a participant's key ratchets to the key Google WebRTC derives, and only that key changes")
    func participantKeyRatchets() {
        provider.setKey(key, with: 1, forParticipant: "alice")
        provider.setKey(key, with: 2, forParticipant: "alice")
        provider.setKey(key, with: 1, forParticipant: "bob")
        #expect(hex(provider.ratchetKey("alice", with: 1)) == next)
        #expect(hex(provider.exportKey("alice", with: 1)) == next)
        #expect(provider.exportKey("alice", with: 2) == key)
        #expect(provider.exportKey("bob", with: 1) == key)
    }

    @Test("the shared key ratchets the same way")
    func sharedKeyRatchets() {
        provider.setSharedKey(key, with: 0)
        #expect(hex(provider.ratchetSharedKey(0)) == next)
        #expect(hex(provider.exportSharedKey(0)) == next)
    }

    @Test("a key that was never set does not ratchet into one")
    func missingKeyStaysMissing() {
        #expect(provider.ratchetKey("alice", with: 1).isEmpty)
        #expect(provider.exportKey("alice", with: 1).isEmpty)
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}
#endif
