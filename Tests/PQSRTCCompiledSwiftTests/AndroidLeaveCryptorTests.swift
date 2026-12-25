import Foundation
import Testing

@testable import PQSRTC

@Suite(.serialized)
struct AndroidLeaveCryptorTests {
    @Test("remove participant disposes native cryptors and audio maps")
    func removeParticipantDisposesNativeCryptorsAndAudioMaps() throws {
        let group = try source("Sources/PQSRTC/RTCSession+GroupCall.swift")
        #expect(group.contains("remoteAudioTracksByParticipantId"))
        #expect(group.contains("disposeReceiverCryptors(forParticipant:"))
    }

    @Test("setFrameEncryptionKey canonicalizes participant id")
    func setFrameEncryptionKeyCanonicalizesParticipantId() throws {
        let cipher = try source("Sources/PQSRTC/RTCSession+RTCCipherTransport.swift")
        let body = try SourceContract.sourceBody(of: "setFrameEncryptionKey", in: cipher)
        #expect(body.contains("conferenceParticipantIdentityKey(participantId)"))
    }

    @Test("hangup wipes Android FrameCryptorKeyProvider; ICE retry keeps it")
    func hangupWipesAndroidKeyProviderIceRetryKeepsIt() throws {
        let shutdown = try source("Sources/PQSRTC/RTCSession+PeerConnection.swift")
        let ice = try source("Sources/PQSRTC/RTCSession+IceFallback.swift")

        #expect(shutdown.contains("resetFrameKeyProviderForHangup()"))
        #expect(shutdown.contains("prepareCryptoStackForNextCallIfNeeded()"))
        #expect(shutdown.contains("clearAndroidSessionRemoteAudioResolvedTrackIdsForNewCall()"))
        #expect(shutdown.contains("androidRemoteAudioResolvedTrackIdsByParticipantId.removeAll()"))

        let iceReset = try SourceContract.sourceBody(of: "resetAttemptFlagsForNewCall", in: ice)
        #expect(iceReset.contains("clearAndroidSessionRemoteAudioResolvedTrackIdsForNewCall()"))

        let cipher = try source("Sources/PQSRTC/RTCSession+RTCCipherTransport.swift")
        #expect(cipher.contains("func resetFrameEncryptionKeyProviderForNewCallAttempt()"))
        #expect(cipher.contains("resetFrameKeyProviderForHangup()"))
        #expect(cipher.contains("clearAndroidSessionRemoteAudioResolvedTrackIdsForNewCall()"))

        let iceRetryBody = try SourceContract.sourceBody(of: "discardPeerConnectionAttemptForRetry", in: ice)
        #expect(iceRetryBody.contains("resetPeerConnectionForRetry()"))
        #expect(!iceRetryBody.contains("resetFrameKeyProviderForHangup()"))
        #expect(!iceRetryBody.contains("clearAndroidSessionRemoteAudioResolvedTrackIdsForNewCall()"))
    }

    /// The reset stops the screen capture and makes a new, live microphone track: before it,
    /// the app is told the share ended and a mute is kept for the connection that follows.
    @Test("Android relay rebuild reports the ended share and keeps a mute, before the client reset")
    func androidRelayRebuildReportsShareAndKeepsMute() throws {
        let ice = try source("Sources/PQSRTC/RTCSession+IceFallback.swift")
        let body = try SourceContract.sourceBody(of: "discardPeerConnectionAttemptForRetry", in: ice)
        let android = try #require(body.range(of: "#if os(Android)", options: .backwards))
        let reset = try #require(body.range(of: "rtcClient.resetPeerConnectionForRetry()"))
        let beforeReset = body[android.upperBound..<reset.lowerBound]
        #expect(beforeReset.contains("notifyLocalScreenShareChanged(isSharing: false)"))
        #expect(beforeReset.contains("rtcClient.isAudioEnabled == false"))
        #expect(beforeReset.contains("pendingAudioEnabledByConnectionId[connectionId] = false"))
    }

    private func source(_ relativePath: String) throws -> String {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: packageRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }
}
