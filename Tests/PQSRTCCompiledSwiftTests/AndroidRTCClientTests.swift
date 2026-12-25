import Foundation
import NeedleTailLogger
import Synchronization
import Testing

@testable import PQSRTC

#if !os(Android) && DEBUG // DEBUG: the Mac has this client only in debug builds
/// The Android call client. It is plain Swift over SwiftRTC, so it runs here as it does on
/// the device; only the camera and the screen are stand-ins.
@Suite(.serialized)
struct AndroidRTCClientTests {
    private let capture = FakeCapture()
    private let client: AndroidRTCClient
    private let salt = Data("salt".utf8)

    init() { client = AndroidRTCClient(capture: capture) }

    private func connect(_ delegate: AndroidPeerConnectionDelegate? = nil) throws -> EnginePeerConnection {
        try client.makeConnection(with: EnginePeerConnectionConfiguration(), delegate: delegate)
    }

    private let none = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

    // MARK: One connection at a time

    @Test("a new connection closes the one it replaces, which reports nothing any more")
    func replacedConnectionIsClosedAndSilent() throws {
        let old = try connect(delegate().0)
        let new = try connect()
        #expect(old.signalingState == .closed)
        #expect(old.delegate == nil)
        #expect(new.signalingState == .stable)
        #expect(!client.peerConnectionIsUsableForTrackResolution(old))
        #expect(client.peerConnectionIsUsableForTrackResolution(new))
    }

    @Test("a late teardown of the last call leaves the next call alone")
    func staleTeardownIsNoOp() throws {
        let old = try connect()
        let new = try connect()
        let camera = try client.prepareVideoSendRecv(id: "next")
        client.retireCurrentNativePeerConnection(old)
        client.resetPeerConnectionForRetry(old)
        #expect(client.peerConnectionIsUsableForTrackResolution(new))
        #expect(new.signalingState == .stable)
        #expect(camera.readyState == .live)
        #expect(capture.events.isEmpty)

        client.retireCurrentNativePeerConnection(new)
        #expect(!client.peerConnectionIsUsableForTrackResolution(new))
        client.resetPeerConnectionForRetry(new)
        #expect(new.signalingState == .closed)
    }

    @Test("ending a call stops the camera and the screen and ends their tracks")
    func resetEndsLocalMedia() throws {
        _ = try connect()
        let camera = try client.prepareVideoSendRecv(id: "a")
        let screen = try client.prepareScreenShareSendRecv(id: "a", width: 100, height: 200, fps: 5)
        client.resetPeerConnectionForRetry()
        #expect(capture.events == ["screen 100x200@5", "stop camera", "stop screen"])
        #expect(camera.readyState == .ended)
        #expect(screen.readyState == .ended)
        client.startLocalVideoCaptureIfNeeded()
        #expect(capture.events.count == 3, "there is no camera track to open the camera for")
    }

    @Test("without a connection, negotiation fails instead of waiting")
    func negotiationWithoutConnectionThrows() async {
        await #expect(throws: AndroidRTCClientError.self) { try await client.createOffer(constraints: none) }
        await #expect(throws: AndroidRTCClientError.self) { try await client.createAnswer(constraints: none) }
        #expect(await client.getInboundRemoteVideoCounters() == nil)
    }

    @Test("the microphone's mute is read back, and a retry's reset forgets it")
    func audioMuteIsReadBack() throws {
        #expect(client.isAudioEnabled == nil)
        _ = try connect()
        try client.prepareAudioSendRecv(id: "a")
        #expect(client.isAudioEnabled == true)
        client.setAudioEnabled(false)
        #expect(client.isAudioEnabled == false)
        // What a relay rebuild reads before this reset, to mute the connection that follows.
        client.resetPeerConnectionForRetry()
        #expect(client.isAudioEnabled == nil)
    }

    // MARK: Camera

    @Test("the camera opens only while its track is on, and goes out with the microphone")
    func cameraFollowsItsTrack() async throws {
        let connection = try connect()
        try client.prepareAudioSendRecv(id: "a")
        let camera = try client.prepareVideoSendRecv(id: "a")
        client.setVideoEnabled(false)
        client.startLocalVideoCaptureIfNeeded()
        #expect(capture.events.isEmpty)
        client.setVideoEnabled(true)
        client.startLocalVideoCaptureIfNeeded()
        #expect(capture.events == ["camera front=true"])

        let sections = EngineSdpSection.sections(of: try await client.createOffer(constraints: none).sdp)
        #expect(sections.map(\.trackId) == ["audio_a", "video_a"])
        #expect(sections.map(\.streamIds) == [["stream_a"], ["stream_a"]])
        #expect(sections.map(\.direction) == [.sendRecv, .sendRecv])
        #expect(connection.senders.contains { $0.track === camera })
    }

    @Test("encoding limits go to the camera's sender, not to the screen's")
    func encodingsGoToTheCamera() throws {
        let connection = try connect()
        _ = try client.prepareVideoSendRecv(id: "a")
        _ = try client.prepareScreenShareSendRecv(id: "a", width: 100, height: 200, fps: 5)
        client.setVideoSenderEncodings(maxBitrateBps: 300_000, maxFramerate: 12)
        let camera = try #require(connection.senders.first { $0.sendsCamera }?.parameters.encodings.first)
        #expect(camera.maxBitrateBps?.intValue == 300_000)
        #expect(camera.maxFramerate?.intValue == 12)
        let screen = try #require(connection.senders.first { $0.sendsScreen })
        #expect(screen.parameters.encodings.allSatisfy { $0.maxBitrateBps?.intValue != 300_000 })
    }

    // MARK: Screen

    @Test("every screen share of a call uses the section that was kept for it")
    func screenReusesItsSection() async throws {
        let connection = try connect()
        try client.prepareAudioSendRecv(id: "a")
        _ = try client.prepareVideoSendRecv(id: "a")
        try client.reserveScreenShareSlot(streamId: "screen_a")
        try client.reserveScreenShareSlot(streamId: "screen_a")
        #expect(connection.transceivers.map(\.direction) == [.sendRecv, .sendRecv, .inactive])

        let first = try client.prepareScreenShareSendRecv(id: "a", width: 100, height: 200, fps: 5)
        #expect(connection.transceivers.map(\.direction) == [.sendRecv, .sendRecv, .sendOnly])
        let shared = EngineSdpSection.sections(of: try await client.createOffer(constraints: none).sdp)
        #expect(shared.last?.streamIds == ["screen_a"])

        client.stopScreenCapture()
        #expect(first.readyState == .ended)
        #expect(connection.transceivers[2].sender.track == nil)
        #expect(connection.transceivers[2].sender.streamIds.isEmpty)
        let stopped = EngineSdpSection.sections(of: try await client.createOffer(constraints: none).sdp)
        #expect(stopped.last?.direction.sends == false)

        let second = try client.prepareScreenShareSendRecv(id: "a", width: 100, height: 200, fps: 5)
        #expect(second !== first)
        #expect(second.readyState == .live)
        #expect(connection.transceivers.count == 3)
        #expect(connection.transceivers[2].sender.track === second)
        #expect(connection.transceivers[2].direction.sends)
        #expect(connection.transceivers[1].sender.sendsCamera)
    }

    /// A one-to-one call keeps no section. The viewer then knows the screen by its name.
    @Test("a screen with no section kept for it gets one of its own, under its name")
    func screenWithoutKeptSection() async throws {
        let connection = try connect()
        _ = connection.addTransceiver(of: .video)
        _ = try client.prepareScreenShareSendRecv(id: "a", width: 100, height: 200, fps: 5)
        let sections = EngineSdpSection.sections(of: try await client.createOffer(constraints: none).sdp)
        #expect(sections.count == 2)
        #expect(sections.last?.trackId == "screen_a")
        #expect(sections.last?.streamIds == ["screen_a"])
        #expect(sections.last?.direction == .sendOnly)
        #expect(connection.transceivers.first?.sender.track == nil, "that section is the camera's")
    }

    // MARK: Keys

    @Test("a retry keeps the call's keys; hangup leaves an empty provider for the next call")
    func keysLastAsLongAsTheCall() throws {
        let key = Data(repeating: 7, count: 32)
        #expect(!client.isFrameKeyProviderReady())
        client.setKey(key, with: 1, forParticipant: "bob", ratchetSalt: salt)
        _ = try connect()
        client.resetPeerConnectionForRetry()
        #expect(client.exportKey(forParticipant: "bob", index: 1) == key)
        client.resetFrameKeyProviderForHangup()
        #expect(client.isFrameKeyProviderReady())
        #expect(client.exportKey(forParticipant: "bob", index: 1).isEmpty)

        // The same salt as before: both sides must ratchet alike.
        client.setKey(key, with: 1, forParticipant: "bob", ratchetSalt: Data("other".utf8))
        let expected = EngineFrameCryptorKeyProvider(ratchetSalt: salt, ratchetWindowSize: 8, sharedKeyMode: false, failureTolerance: 32, keyRingSize: 16)
        expected.setKey(key, with: 1, forParticipant: "bob")
        #expect(client.ratchetKey(forParticipant: "bob", index: 1) == expected.ratchetKey("bob", with: 1))
    }

    @Test("senders wait for a connection and for keys")
    func sendersNeedConnectionAndKeys() throws {
        #expect(!client.createSenderEncryptedFrame(participant: "me", connectionId: "c"))
        _ = try connect()
        #expect(!client.createSenderEncryptedFrame(participant: "me", connectionId: "c"))
        client.ensureKeyProvider(sharedKeyMode: false, ratchetSalt: salt)
        #expect(client.createSenderEncryptedFrame(participant: "me", connectionId: "c"))
    }

    /// Someone who left the call may still hold the key before.
    @Test("senders move to a new key when it is set, whether they were bound before it or after")
    func sendersUseTheNewestKey() throws {
        var cryptors = AndroidFrameCryptors(handlers: AndroidFrameCryptorHandlers())
        let connection = try connect()
        try client.prepareAudioSendRecv(id: "a")
        _ = try client.prepareVideoSendRecv(id: "a")
        let key = Data(repeating: 7, count: 32)
        cryptors.setKey(key, with: 3, forParticipant: "Me", ratchetSalt: salt)
        cryptors.attachSenders(connection.senders, participantId: "me")
        #expect(connection.senders.map { $0.cryptor.current?.keySlot } == [3, 3])
        cryptors.setKey(key, with: 5, forParticipant: "bob", ratchetSalt: salt)
        #expect(connection.senders.map { $0.cryptor.current?.keySlot } == [3, 3])
        cryptors.setKey(key, with: 4, forParticipant: "me", ratchetSalt: salt)
        #expect(connection.senders.map { $0.cryptor.current?.keySlot } == [4, 4])
        cryptors.resetProvider()
        cryptors.attachSenders(connection.senders, participantId: "me")
        #expect(connection.senders.map { $0.cryptor.current?.keySlot } == [0, 0])
    }

    // MARK: The other side

    /// Sound that plays before its cryptor is bound is noise.
    @Test("remote sound is silent from its arrival until its cryptor is bound")
    func remoteAudioIsHeld() async throws {
        client.ensureKeyProvider(sharedKeyMode: false, ratchetSalt: salt)
        let (delegate, notifications) = delegate()
        let connection = try connect(delegate)
        let peer = try await offerFromPeer()
        defer { peer.close() }
        let sound = try #require(client.getRemoteAudioTrackById(peerConnection: connection, trackId: "audio_bob"))

        // As the connection's event arrives at the session: already silent.
        #expect(await arrival(of: "audio_bob", in: notifications) != nil)
        #expect(!sound.isEnabled)
        #expect(!client.hasAudioReceiverCryptor(for: "bob"))

        client.createReceiverEncryptedFrame(participant: "bob", connectionId: "c", trackKind: "audio", trackId: "audio_bob")
        #expect(sound.isEnabled)
        #expect(client.hasAudioReceiverCryptor(for: "BOB"))
        client.disposeReceiverCryptors(forParticipant: "Bob")
        #expect(!client.hasAudioReceiverCryptor(for: "bob"))
    }

    /// Every renegotiation of an SFU call asks for the binding again. A new cryptor for the
    /// same receiver would start over with no state, and the picture would freeze.
    @Test("a receiver that did not change keeps its cryptor")
    func receiverKeepsItsCryptor() async throws {
        client.ensureKeyProvider(sharedKeyMode: false, ratchetSalt: salt)
        let connection = try connect()
        let peer = try await offerFromPeer()
        defer { peer.close() }
        client.createReceiverEncryptedFrame(participant: "bob", connectionId: "c")
        let bound = connection.receivers.map { $0.cryptor.current }
        #expect(bound.allSatisfy { $0?.isEnabled == true && $0?.participant == "bob" })
        client.createReceiverEncryptedFrame(participant: "bob", connectionId: "c")
        #expect(zip(bound, connection.receivers).allSatisfy { $0 === $1.cryptor.current })
        client.disposeReceiverCryptors(forParticipant: "bob")
        #expect(bound.allSatisfy { $0?.isEnabled == false })
    }

    @Test("remote sound plays at once in a call without keys")
    func unencryptedAudioPlays() async throws {
        let (delegate, notifications) = delegate()
        let connection = try connect(delegate)
        let peer = try await offerFromPeer()
        defer { peer.close() }
        #expect(await arrival(of: "audio_bob", in: notifications) == ["stream_bob"])
        #expect(client.getRemoteAudioTrackById(peerConnection: connection, trackId: "audio_bob")?.isEnabled == true)
    }

    @Test("remote tracks are found by name and by section, and not on a retired connection")
    func remoteLookups() async throws {
        let connection = try connect()
        let peer = try await offerFromPeer()
        defer { peer.close() }
        let mids = connection.transceivers.map(\.mid)
        let camera = try #require(client.getRemoteVideoTrack(peerConnection: connection))
        let screen = try #require(client.getRemoteScreenVideoTrack(peerConnection: connection))
        #expect(camera.trackId == "video_bob")
        #expect(screen.trackId == "screen_bob")
        #expect(client.getRemoteVideoTrackById(peerConnection: connection, trackId: "video_bob") === camera)
        #expect(client.getRemoteVideoTrackByMid(peerConnection: connection, mid: " \(mids[1]) ") === camera)
        #expect(client.getRemoteVideoTrackByMid(peerConnection: connection, mid: mids[2]) == nil)
        #expect(client.getRemoteVideoTrackByMid(peerConnection: connection, mid: " ") == nil)
        #expect(client.getRemoteScreenVideoTrackByMid(peerConnection: connection, mid: mids[2]) === screen)
        #expect(client.getRemoteScreenVideoTrackById(peerConnection: connection, trackId: "screen_bob") === screen)
        #expect(client.getRemoteAudioTrackByMid(peerConnection: connection, mid: mids[0])?.trackId == "audio_bob")

        client.retireCurrentNativePeerConnection(connection)
        #expect(client.getRemoteVideoTrack(peerConnection: connection) == nil)
        #expect(client.getRemoteAudioTrackByMid(peerConnection: connection, mid: mids[0]) == nil)
    }

    @Test("the session hears that the other side took its camera away")
    func removedVideoIsReported() async throws {
        let (delegate, notifications) = delegate()
        _ = try connect(delegate)
        let peer = try await offerFromPeer()
        defer { peer.close() }
        let answer = try await client.createAnswer(constraints: none)
        try await client.setLocalDescription(answer)
        try await peer.setRemoteDescription(answer)
        _ = peer.removeTrack(try #require(peer.senders.first { $0.sendsCamera }))
        let offer = try await peer.offer(for: none)
        try await peer.setLocalDescription(offer)
        try await client.setRemoteDescription(offer)
        #expect(await first(in: notifications) {
            if case .startedReceiving(_, "removed_video") = $0 { return true }
            return nil
        } == true)
    }

    @Test("a delegate that is shut down reports nothing")
    func shutDownDelegateIsSilent() async throws {
        let (delegate, notifications) = delegate()
        await delegate.shutdown()
        _ = try connect(delegate)
        let peer = try await offerFromPeer()
        defer { peer.close() }
        #expect(await arrival(of: "audio_bob", in: notifications, within: .milliseconds(500)) == nil)
    }

    // MARK: Helpers

    private func delegate() -> (AndroidPeerConnectionDelegate, AsyncStream<PeerConnectionNotifications?>) {
        let (stream, continuation) = AsyncStream<PeerConnectionNotifications?>.makeStream()
        let delegate = AndroidPeerConnectionDelegate(connectionId: "c", logger: NeedleTailLogger(), continuation: continuation)
        delegate.setRTCClient(client)
        return (delegate, stream)
    }

    /// Bob offers a microphone, a camera and a screen, and the client takes the offer.
    private func offerFromPeer() async throws -> EnginePeerConnection {
        let factory = EnginePeerConnectionFactory()
        let peer = EnginePeerConnection(configuration: EnginePeerConnectionConfiguration(), delegate: nil)
        _ = peer.add(factory.audioTrack(withTrackId: "audio_bob"), streamIds: ["stream_bob"])
        _ = peer.add(factory.videoTrack(with: factory.videoSource(), trackId: "video_bob"), streamIds: ["stream_bob"])
        _ = peer.add(factory.videoTrack(with: factory.screenSource(), trackId: "screen_bob"), streamIds: ["stream_bob"])
        let offer = try await peer.offer(for: none)
        try await peer.setLocalDescription(offer)
        try await client.setRemoteDescription(offer)
        return peer
    }

    /// The streams a track was announced with, or nil when it was not.
    private func arrival(of trackId: String, in notifications: AsyncStream<PeerConnectionNotifications?>,
                         within limit: Duration = .seconds(5)) async -> [String]? {
        await first(in: notifications, within: limit) {
            if case .didAddReceiver(_, _, let streams, trackId) = $0 { return streams }
            return nil
        }
    }

    private func first<T: Sendable>(in notifications: AsyncStream<PeerConnectionNotifications?>, within limit: Duration = .seconds(5),
                                    _ wanted: @escaping @Sendable (PeerConnectionNotifications) -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask {
                for await notification in notifications {
                    if let notification, let found = wanted(notification) { return found }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}

private final class FakeCapture: AndroidCapture {
    private let log = Mutex<[String]>([])
    var events: [String] { log.withLock { $0 } }
    func startCamera(useFrontCamera: Bool, into source: EngineVideoSource) { log.withLock { $0.append("camera front=\(useFrontCamera)") } }
    func stopCamera() { log.withLock { $0.append("stop camera") } }
    func startScreen(width: Int, height: Int, fps: Int, into source: EngineVideoSource) { log.withLock { $0.append("screen \(width)x\(height)@\(fps)") } }
    func stopScreen() { log.withLock { $0.append("stop screen") } }
}
#endif
