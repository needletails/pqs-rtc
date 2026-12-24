import BinaryCodable
import Crypto
import DoubleRatchetKit
import Foundation
import Testing

@testable import PQSRTC

/// The bytes here were written by the 1.2.0 sources. They hold the type's own name, its property names and its
/// case names, and the other side refuses a type with another name. When one of these tests fails, calls between
/// this version and a 1.x phone break: undo the rename instead of changing the bytes.
@Suite struct SentBytesTests {
    @Test func call() throws {
        try matches(makeCall(), "Ak5CVE4LAAAAUFFTUlRDLkNhbGwTAAAAAgAAAGlkEQAAAAFrHw5SPB1MbppXDSyOS3oQDwAAAHNoYXJlZE1lc3NhZ2VJZAwAAAABBwAAAG1lc3NhZ2UVAAAAc2hhcmVkQ29tbXVuaWNhdGlvbklkCQAAAAEEAAAAcm9vbQ0AAABjaGFubmVsV2lyZUlkCgAAAAEFAAAAI3dpcmUSAAAAY2hhbm5lbERpc3BsYXlOYW1lCwAAAAEGAAAARmFtaWx5BgAAAHNlbmRlclUAAAABAwAAAAoAAABzZWNyZXROYW1lCgAAAAEFAAAAYWxpY2UIAAAAbmlja25hbWUKAAAAAQUAAABBbGljZQgAAABkZXZpY2VJZAoAAAABBQAAAHBob25lCgAAAHJlY2lwaWVudHNUAAAAAQEAAAABAwAAAAoAAABzZWNyZXROYW1lCAAAAAEDAAAAYm9iCAAAAG5pY2tuYW1lCAAAAAEDAAAAQm9iCAAAAGRldmljZUlkCAAAAAEDAAAAbWFjCQAAAGNyZWF0ZWRBdAkAAAABAAAAAITXx0EJAAAAdXBkYXRlZEF0CQAAAAEAAAAAhNfHQQcAAABlbmRlZEF0CQAAAAEAAAAAhNfHQQ0AAABzdXBwb3J0c1ZpZGVvAgAAAAEBCgAAAHVuYW5zd2VyZWQCAAAAAQEIAAAAcmVqZWN0ZWQCAAAAAQAGAAAAZmFpbGVkAgAAAAEACAAAAGlzQWN0aXZlAgAAAAEBEgAAAGZyYW1lSWRlbnRpdHlQcm9wcwEAAAAAFgAAAHNpZ25hbGluZ0lkZW50aXR5UHJvcHMBAAAAAAgAAABtZXRhZGF0YQgAAAABAwAAAAECAxIAAABjb25mZXJlbmNlUGFzc3dvcmQJAAAAAQQAAAB3b3Jk")
        var call = try makeCall()
        call.frameIdentityProps = try makeIdentity()
        call.signalingIdentityProps = try makeIdentity()
        try matches(call, sha256: "9564862343d62f06eab4f749d71e3b753ae9261f739e9a980063c1b252159dad")
    }

    @Test func participants() throws {
        try matches(Call.Participant(secretName: "alice", nickname: "Alice", deviceId: "phone"), "Ak5CVE4XAAAAUFFTUlRDLkNhbGwuUGFydGljaXBhbnQDAAAACgAAAHNlY3JldE5hbWUKAAAAAQUAAABhbGljZQgAAABuaWNrbmFtZQoAAAABBQAAAEFsaWNlCAAAAGRldmljZUlkCgAAAAEFAAAAcGhvbmU=")
        try matches(RTCGroupCall.Participant(id: "alice", demuxId: 9), "Ak5CVE4fAAAAUFFTUlRDLlJUQ0dyb3VwQ2FsbC5QYXJ0aWNpcGFudAIAAAACAAAAaWQKAAAAAQUAAABhbGljZQcAAABkZW11eElkCQAAAAEJAAAAAAAAAA==")
        try matches([RTCGroupCall.Participant(id: "alice", demuxId: 9), .init(id: "bob")], "Ak5CVE4sAAAAU3dpZnQuQXJyYXk8UFFTUlRDLlJUQ0dyb3VwQ2FsbC5QYXJ0aWNpcGFudD4CAAAAAQIAAAACAAAAaWQKAAAAAQUAAABhbGljZQcAAABkZW11eElkCQAAAAEJAAAAAAAAAAEBAAAAAgAAAGlkCAAAAAEDAAAAYm9i")
    }

    @Test func descriptions() throws {
        try matches(SessionDescription(fromRTC: .init(type: .offer, sdp: "v=0")), "Ak5CVE4ZAAAAUFFTUlRDLlNlc3Npb25EZXNjcmlwdGlvbgIAAAADAAAAc2RwCAAAAAEDAAAAdj0wBAAAAHR5cGUKAAAAAQUAAABvZmZlcg==")
        try matches(SessionDescription(fromRTC: .init(type: .prAnswer, sdp: "v=0")), "Ak5CVE4ZAAAAUFFTUlRDLlNlc3Npb25EZXNjcmlwdGlvbgIAAAADAAAAc2RwCAAAAAEDAAAAdj0wBAAAAHR5cGUNAAAAAQgAAABwckFuc3dlcg==")
        try matches(SessionDescription(fromRTC: .init(type: .answer, sdp: "v=0")), "Ak5CVE4ZAAAAUFFTUlRDLlNlc3Npb25EZXNjcmlwdGlvbgIAAAADAAAAc2RwCAAAAAEDAAAAdj0wBAAAAHR5cGULAAAAAQYAAABhbnN3ZXI=")
        try matches(SessionDescription(fromRTC: .init(type: .rollback, sdp: "v=0")), "Ak5CVE4ZAAAAUFFTUlRDLlNlc3Npb25EZXNjcmlwdGlvbgIAAAADAAAAc2RwCAAAAAEDAAAAdj0wBAAAAHR5cGUNAAAAAQgAAAByb2xsYmFjaw==")
    }

    @Test func candidate() throws {
        try matches(IceCandidate(id: 3, sdp: "candidate:1", sdpMLineIndex: 1, sdpMid: "0"), "Ak5CVE4TAAAAUFFTUlRDLkljZUNhbmRpZGF0ZQQAAAACAAAAaWQJAAAAAQMAAAAAAAAAAwAAAHNkcBAAAAABCwAAAGNhbmRpZGF0ZToxDQAAAHNkcE1MaW5lSW5kZXgJAAAAAQEAAAAAAAAABgAAAHNkcE1pZAYAAAABAQAAADA=")
    }

    @Test func packets() throws {
        try matches(makePacket(.offer), sha256: "985a4c37a06a676ac904c55f9cd428b84c107fef96588fdb57e9407c3653cf62")
        try matches(makePacket(.answer), sha256: "092b4a03556f433f9af259bf543d10df0d15b047af77faf490289c727b0ee2e4")
        try matches(makePacket(.candidate), sha256: "7069570ceee3ae0182bb89e5f32bd48f09005f1832f8390eaf7178d17ea23278")
        try matches(makePacket(.handshakeComplete), sha256: "1cdc9eb2d2f1c007bae37e5dc08554bb6d10ecee1016d2c0a74e79c80b02829b")
        try matches(makePacket(.mediaReady), sha256: "6ad806555d72e5be5642114be7e28e90ff10b74efe7a5055d1e4facec0ab227c")
        try matches(makePacket(.participants), sha256: "355f2867f3cf142707b807925a0a9b89f9e040b9c7a5a66f3eb8c61c6e03aeed")
        try matches(makePacket(.participantDemuxId), sha256: "e3ec40df1f77581529e83f7a611634c90c4313dd7b711626b82c9f0ad6b9ca32")
        try matches(makePacket(.screenSharePreempt), sha256: "38da0a3f985aaf51f3a49f70297d350edfdff48616ff647436d3050512292479")
    }

    @Test func screenSharePreempt() throws {
        try matches(ScreenSharePreemptCommand(targetParticipantSecretName: "alice"), "Ak5CVE4gAAAAUFFTUlRDLlNjcmVlblNoYXJlUHJlZW1wdENvbW1hbmQBAAAAGwAAAHRhcmdldFBhcnRpY2lwYW50U2VjcmV0TmFtZQoAAAABBQAAAGFsaWNl")
    }

    @Test func endStates() throws {
        try matches(CallStateMachine.EndState.userInitiated, "Ak5CVE4gAAAAUFFTUlRDLkNhbGxTdGF0ZU1hY2hpbmUuRW5kU3RhdGUNAAAAdXNlckluaXRpYXRlZA==")
        try matches(CallStateMachine.EndState.partnerInitiated, "Ak5CVE4gAAAAUFFTUlRDLkNhbGxTdGF0ZU1hY2hpbmUuRW5kU3RhdGUQAAAAcGFydG5lckluaXRpYXRlZA==")
        try matches(CallStateMachine.EndState.userInitiatedUnanswered, "Ak5CVE4gAAAAUFFTUlRDLkNhbGxTdGF0ZU1hY2hpbmUuRW5kU3RhdGUXAAAAdXNlckluaXRpYXRlZFVuYW5zd2VyZWQ=")
        try matches(CallStateMachine.EndState.partnerInitiatedUnanswered, "Ak5CVE4gAAAAUFFTUlRDLkNhbGxTdGF0ZU1hY2hpbmUuRW5kU3RhdGUaAAAAcGFydG5lckluaXRpYXRlZFVuYW5zd2VyZWQ=")
        try matches(CallStateMachine.EndState.partnerInitiatedRejected, "Ak5CVE4gAAAAUFFTUlRDLkNhbGxTdGF0ZU1hY2hpbmUuRW5kU3RhdGUYAAAAcGFydG5lckluaXRpYXRlZFJlamVjdGVk")
        try matches(CallStateMachine.EndState.failed, "Ak5CVE4gAAAAUFFTUlRDLkNhbGxTdGF0ZU1hY2hpbmUuRW5kU3RhdGUGAAAAZmFpbGVk")
        try matches(CallStateMachine.EndState.auxiliaryDeviceAnswered, "Ak5CVE4gAAAAUFFTUlRDLkNhbGxTdGF0ZU1hY2hpbmUuRW5kU3RhdGUXAAAAYXV4aWxpYXJ5RGV2aWNlQW5zd2VyZWQ=")
    }

    /// `value` is written as `bytes`, and `bytes` are read back as the same value.
    private func matches<T: Codable>(_ value: T, _ bytes: String, at location: SourceLocation = #_sourceLocation) throws {
        let sent = try #require(Data(base64Encoded: bytes))
        #expect(try BinaryEncoder().encode(value) == sent, sourceLocation: location)
        #expect(try BinaryEncoder().encode(BinaryDecoder().decode(T.self, from: sent)) == sent, sourceLocation: location)
    }

    /// For the values that carry a long public key: only the hash of the bytes is kept here.
    private func matches<T: Codable>(_ value: T, sha256: String, at location: SourceLocation = #_sourceLocation) throws {
        let bytes = try BinaryEncoder().encode(value)
        try #require(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == sha256, sourceLocation: location)
        #expect(try BinaryEncoder().encode(BinaryDecoder().decode(T.self, from: bytes)) == bytes, sourceLocation: location)
    }

    private let id = UUID(uuidString: "6B1F0E52-3C1D-4C6E-9A57-0D2C8E4B7A10")!
    private let date = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func makeCall() throws -> Call {
        var call = try Call(
            id: id, sharedMessageId: "message", sharedCommunicationId: "room",
            sender: .init(secretName: "alice", nickname: "Alice", deviceId: "phone"),
            recipients: [.init(secretName: "bob", nickname: "Bob", deviceId: "mac")],
            createdAt: date, updatedAt: date, endedAt: date, supportsVideo: true,
            unanswered: true, rejected: false, failed: false, isActive: true, metadata: Data([1, 2, 3]))
        call.channelWireId = "#wire"
        call.channelDisplayName = "Family"
        call.conferencePassword = "word"
        return call
    }

    private func makeIdentity() throws -> SessionIdentity.UnwrappedProps {
        .init(
            secretName: "alice", deviceId: id, sessionContextId: 7, longTermPublicKey: Data(repeating: 1, count: 32),
            signingPublicKey: Data(repeating: 2, count: 32), mlKEMPublicKey: try .init(id: id, Data(repeating: 3, count: 1568)),
            oneTimePublicKey: try .init(id: id, Data(repeating: 4, count: 32)), deviceName: "Phone", serverTrusted: true,
            previousRekey: date, isMasterDevice: true, verificationCode: "code")
    }

    private func makePacket(_ flag: PacketFlag) throws -> RatchetMessagePacket {
        let header = EncryptedHeader(
            remoteLongTermPublicKey: Data(repeating: 1, count: 32), remoteOneTimePublicKey: try .init(id: id, Data(repeating: 4, count: 32)),
            remoteMLKEMPublicKey: try .init(id: id, Data(repeating: 3, count: 1568)), headerCiphertext: Data([5]),
            messageCiphertext: Data([6]), oneTimeKeyId: id, mlKEMOneTimeKeyId: id, encrypted: Data([7]))
        return .init(sfuIdentity: "room", header: header, ratchetMessage: .init(header: header, ciphertext: Data([8])), flag: flag)
    }
}
