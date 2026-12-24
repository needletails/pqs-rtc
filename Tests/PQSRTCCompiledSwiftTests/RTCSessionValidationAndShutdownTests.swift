import DoubleRatchetKit
import Foundation
import Testing

@testable import PQSRTC

@Suite(.serialized)
struct RTCSessionValidationAndShutdownTests {
    @Test
    func createCryptoPeerConnectionThrowsWhenIdentityPropsMissing() async throws {
        let sender = try Call.Participant(secretName: "s", nickname: "S", deviceId: "sd")
        let recipient = try Call.Participant(secretName: "r", nickname: "R", deviceId: "rd")
        let call = try Call(
            sharedCommunicationId: UUID().uuidString,
            sender: sender,
            recipients: [recipient],
            supportsVideo: false,
            isActive: true
        )

        let session = await RTCSession(
            iceServers: ["stun:stun.l.google.com:19302"],
            username: "",
            password: "",
            delegate: nil
        )

        var thrownRTCError: RTCSessionError?
        do {
            try await session.createCryptoPeerConnection(with: call)
        } catch let error as RTCSessionError {
            thrownRTCError = error
        } catch {
            throw error
        }

        // Missing remote identity props should fail fast.
        #expect(thrownRTCError != nil, "Expected an RTCSessionError but got \(String(describing: thrownRTCError))")

        await session.shutdown(with: nil)
    }

    @Test
    func shutdownClearsKeyManagerState() async throws {
        let session = await RTCSession(
            iceServers: ["stun:stun.l.google.com:19302"],
            username: "",
            password: "",
            delegate: nil
        )

        // Populate KeyManager with representative state.
        let local = try await session.keyManager.generateSenderIdentity(connectionId: UUID().uuidString, secretName: "alice")
        let props = await local.sessionIdentity.props(symmetricKey: local.symmetricKey)
        #expect(props != nil)

        if let props {
            _ = try await session.keyManager.createRecipientIdentity(connectionId: UUID().uuidString, props: props)
        }

        let otpk = Curve25519.KeyAgreement.PrivateKey()
        let otpkId = UUID()
        let stored = try DoubleRatchetKit.X25519PrivateKey(id: otpkId, otpk.rawRepresentation)
        await session.keyManager.storeOneTimeKey(stored, id: otpkId)

        await session.keyManager.storeCiphertext(connectionId: "conn-pending", ciphertext: Data([0x01, 0x02, 0x03]))

        #expect(await session.keyManager.oneTimeKeyCount() > 0)
        #expect(await session.keyManager.sessionIdentityCount() > 0)
        let bundle = try await session.keyManager.fetchCallKeyBundle()
        #expect(bundle.connectionId == local.connectionId)
        #expect(await session.keyManager.fetchCiphertext(connectionId: "conn-pending") != nil)

        await session.shutdown(with: nil)

        #expect(await session.keyManager.oneTimeKeyCount() == 0)
        #expect(await session.keyManager.sessionIdentityCount() == 0)
        do {
            _ = try await session.keyManager.fetchCallKeyBundle()
            Issue.record("Expected fetchCallKeyBundle() to throw after shutdown")
        } catch is RTCSessionError {
            // Expected: shutdown clears the local call key bundle.
        } catch {
            Issue.record("Unexpected error after shutdown: \(error)")
        }
        #expect(await session.keyManager.fetchCiphertext(connectionId: "conn-pending") == nil)
    }
}
