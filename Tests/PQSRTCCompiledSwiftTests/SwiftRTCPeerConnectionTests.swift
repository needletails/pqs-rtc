import CoreVideo
import Foundation
import NeedleTailLogger
import SwiftRTC
import Synchronization
import Testing
@testable import PQSRTC

#if !os(Android)
/// Two connections over this machine's network: SwiftRTC under pqs-rtc's own types.
@Suite(.serialized)
struct SwiftRTCPeerConnectionTests {
    @Test("a camera picture arrives on the other side, also in VP8 where the other side has no H.264", arguments: ["h264", "vp8"])
    func videoArrives(codec: String) async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: false, only: codec)
        defer { call.close() }
        #expect(try await call.connects())
        #expect(await call.picturesArrive(within: 10))
        #expect(call.receivedSize == CGSize(width: 320, height: 240))

        let report = await withCheckedContinuation { done in call.callee.statistics { done.resume(returning: $0) } }
        let inbound = try #require(report.statistics.values.first { $0.type == "inbound-rtp" })
        #expect((inbound.values["framesDecoded"] as? NSNumber)?.intValue ?? 0 > 0)
        #expect((inbound.values["packetsReceived"] as? NSNumber)?.intValue ?? 0 > 0)
    }

    /// On a narrow path a camera is sent smaller and sharp; a screen at full size, to be read.
    @Test("a camera takes the size its bitrate carries, a screen keeps its own", arguments: [false, true])
    func pictureSize(isScreen: Bool) async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: false, only: "vp8", source: EngineVideoSource(isScreen: isScreen), width: 1_280, height: 720)
        defer { call.close() }
        let sender = try #require(call.caller.senders.first)
        let limits = sender.parameters
        limits.encodings.first?.maxBitrateBps = 200_000
        sender.parameters = limits
        #expect(try await call.connects())
        #expect(await call.picturesArrive(within: 10))
        #expect(call.receivedSize == (isScreen ? CGSize(width: 1_280, height: 720) : CGSize(width: 640, height: 360)))
    }

    /// H.264 encoders take even sizes only. A shared screen or window can have any: the
    /// first is a 16-inch MacBook Pro's.
    @Test("a picture with an odd side arrives, without its last row or column", arguments: ["h264", "vp8"],
          [CGSize(width: 1_728, height: 1_117), CGSize(width: 739, height: 1_600)])
    func oddPictureSize(codec: String, size: CGSize) async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: false, only: codec, source: EngineVideoSource(isScreen: true),
                                          width: Int(size.width), height: Int(size.height))
        defer { call.close() }
        #expect(try await call.connects())
        #expect(await call.picturesArrive(within: 10))
        #expect(call.receivedSize == (size.width == 739 ? CGSize(width: 738, height: 1_600) : CGSize(width: 1_728, height: 1_116)))
    }

    /// An encrypted call must never fall back to media the SFU can read.
    @Test("with frame encryption required and no cryptor, nothing is sent or shown")
    func encryptedCallWithoutCryptorCarriesNothing() async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: true)
        defer { call.close() }
        #expect(try await call.connects())
        #expect(await !call.picturesArrive(within: 3))

        let report = await withCheckedContinuation { done in call.caller.statistics { done.resume(returning: $0) } }
        let sent = report.statistics.values.filter { $0.type == "outbound-rtp" }
            .reduce(0) { $0 + (($1.values["packetsSent"] as? NSNumber)?.intValue ?? 0) }
        #expect(sent == 0)
    }

    @Test("an encrypted camera is shown with its sender's key, across a change of key, and not once its cryptor is off", arguments: ["h264", "vp8"])
    func encryptedVideoArrives(codec: String) async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: true, only: codec)
        defer { call.close() }
        let alice = keys(), bob = keys()
        let first = Data(repeating: 1, count: 32), second = Data(repeating: 2, count: 32)
        alice.setKey(first, with: 0, forParticipant: "alice")
        bob.setKey(first, with: 0, forParticipant: "alice")
        let states = States()
        let sealing = try call.sealing(as: "alice", alice)
        let opening = try call.opening(from: "alice", bob, states)
        #expect(try await call.connects())
        #expect(await call.picturesArrive(within: 10))
        #expect(await states.arrives(.ok))

        // The sender moves to a key the viewer does not have yet, and then gets.
        alice.setKey(second, with: 1, forParticipant: "alice")
        sealing.keyIndex = 1
        #expect(await states.arrives(.missingKey))
        bob.setKey(second, with: 1, forParticipant: "alice")
        #expect(await states.arrives(.ok))
        #expect(await call.picturesArrive(within: 10))

        sealing.enabled = false
        try await Task.sleep(for: .milliseconds(500))
        #expect(await !call.picturesArrive(within: 2))
        withExtendedLifetime((sealing, opening)) {}
    }

    /// An SFU that passes Bob's camera off as Alice's must not get away with it.
    @Test("a camera sealed with someone else's key is not shown, and the cryptor says so")
    func otherKeyDoesNotOpen() async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: true)
        defer { call.close() }
        let sender = keys(), viewer = keys()
        sender.setKey(Data(repeating: 1, count: 32), with: 0, forParticipant: "bob")
        viewer.setKey(Data(repeating: 1, count: 32), with: 0, forParticipant: "bob")
        viewer.setKey(Data(repeating: 2, count: 32), with: 0, forParticipant: "alice")
        let states = States()
        let sealing = try call.sealing(as: "bob", sender)
        let opening = try call.opening(from: "alice", viewer, states)
        #expect(try await call.connects())
        #expect(await states.arrives(.decryptionFailed))
        #expect(await !call.picturesArrive(within: 2))
        withExtendedLifetime((sealing, opening)) {}
    }

    private func keys() -> EngineFrameCryptorKeyProvider {
        EngineFrameCryptorKeyProvider(ratchetSalt: Data("salt".utf8), ratchetWindowSize: 8, sharedKeyMode: false, failureTolerance: 32, keyRingSize: 16)
    }

    @Test("pictures sent in the clear are not shown by a side that requires frame encryption")
    func clearPicturesAreRefused() async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: false, calleeRequiresFrameEncryption: true)
        defer { call.close() }
        #expect(try await call.connects())
        #expect(await !call.picturesArrive(within: 3))
    }

    @Test("the sent description is the caller's edit: an edited direction takes effect")
    func editedDirectionTakesEffect() async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: false) { offer in
            offer.replacingOccurrences(of: "a=sendrecv", with: "a=recvonly")
        }
        defer { call.close() }
        #expect(call.caller.localDescription?.sdp.contains("a=recvonly") == true)
        #expect(try await call.connects())
        #expect(await !call.picturesArrive(within: 3))
    }

    /// The SFU rejects the sections of a participant who left, and gives their places, under new
    /// mids, to the tracks of whoever comes next: the same person, by the same names, or another.
    @Test("a track in the place of one that ended is announced as a new one, and found by its name", arguments: ["alice", "carol"])
    func sectionsAreReused(next: String) async throws {
        let room = try await RelayingSFU()
        let first = try await room.relay("alice")
        try await room.negotiate()
        #expect(room.log == ["+audio_alice", "+video_alice"])
        for section in first { await section.stop() }
        try await room.negotiate()
        #expect(room.log == ["+audio_alice", "+video_alice", "-audio_alice", "-video_alice"])
        #expect(room.heldTracks == [])
        _ = try await room.relay(next)
        try await room.negotiate()
        #expect(room.log.suffix(2) == ["+audio_\(next)", "+video_\(next)"] && room.log.count == 6)
        #expect(room.heldTracks == ["audio_\(next)", "video_\(next)"])
        await room.close()
    }

    /// An offer of the viewer's own overtakes the SFU's, which takes its offer back. The viewer
    /// answers that one all the same, and then gets the same tracks under new mids.
    @Test("tracks of an offer that was taken back make way for those of the next")
    func offerTakenBack() async throws {
        let room = try await RelayingSFU()
        _ = try await room.relay("alice")
        _ = try await room.offer()
        try await room.sfu.rollback()
        try await room.negotiate()
        #expect(room.log == ["+audio_alice", "+video_alice", "-audio_alice", "-video_alice", "+audio_alice", "+video_alice"])
        #expect(room.heldTracks == ["audio_alice", "video_alice"])
        // Nothing of the first offer is left in what the viewer offers.
        let none = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        #expect(EngineSdpSection.sections(of: try await room.viewer.offer(for: none).sdp).count == 3)
        await room.close()
    }

    /// The SFU moves a call to another codec when somebody joins who lacks the first.
    @Test("the camera follows the SFU to another codec in the middle of a call, beginning with a keyframe")
    func cameraFollowsTheCodec() async throws {
        let call = try await FilmingClient()
        let camera = call.camera
        var frames = camera.frames.makeAsyncIterator()
        #expect(await camera.videoCodec == .h264)
        for codec in [VideoCodecKind.h264, .vp8, .h264] {
            try await call.change(to: codec)
            #expect(await camera.videoCodec == codec)
            let deadline = ContinuousClock.now + .seconds(10)
            var first: EncodedVideoFrame?
            while first == nil, ContinuousClock.now < deadline, case .video(let frame)? = await frames.next() {
                if frame.codec == codec { first = frame }
            }
            #expect(first?.isKeyframe == true)
        }
        await call.close()
    }

    /// After a lost picture SwiftRTC holds those that build on it back until a keyframe. Rebinding
    /// a decoder that only waits makes the wait longer; one that gets pictures and shows none is stuck.
    @Test("only a decoder that gets its pictures is taken for stuck", .timeLimit(.minutes(1)))
    func heldBackPictures() async throws {
        let call = try await FilmingClient(codecs: [.h264])
        let session = try await call.session()
        func flow() async throws -> RTCSession.InboundVideoFlowCheck { try #require(await session.evaluateInboundRemoteVideoFlow(connectionId: call.id)) }
        func isRebound(_ flow: RTCSession.InboundVideoFlowCheck) -> Bool {
            RTCSession.shouldAttemptInboundRemoteVideoRendererRecovery(inboundFlow: flow, callbackAgeMs: 4_000, hasAnyCallbacks: true)
        }
        // The SFU sends the camera its own pictures.
        try await call.sendBack(20)
        _ = try await flow()
        try await call.sendBack(20)
        #expect(try await flow().state == .advancingIngress)

        // A picture that cannot be read, here an H.264 aggregate of nothing, is lost to the viewer.
        try await call.send([0, 0, 0, 1, 0x78, 0])
        try await call.sendBack(5, keyframes: false)
        _ = try await flow()
        try await call.sendBack(20, keyframes: false)
        let waiting = try await flow()
        #expect(waiting.state == .decodeStalled && waiting.deltaPacketsReceived > 0)
        #expect(RTCSession.inboundFlowIndicatesKeyframeStarvation(waiting))
        #expect(!isRebound(waiting))

        // The keyframe comes, and then pictures that are read and make no sense.
        await call.camera.requestKeyframe()
        try await call.sendBack(20, fromKeyframe: true)
        #expect(try await flow().state == .advancingIngress)
        for _ in 0..<5 { try await call.send([0, 0, 0, 1, 0x41] + Array(repeating: 0xFF, count: 40)) }
        _ = try await flow()
        for _ in 0..<20 { try await call.send([0, 0, 0, 1, 0x41] + Array(repeating: 0xFF, count: 40)) }
        let stuck = try await flow()
        #expect(stuck.deltaFramesReceived > 0 && stuck.deltaFramesDecoded == 0)
        #expect(isRebound(stuck))
        await session.shutdown(with: nil)
        await call.close()
    }

    /// 1.x seals frames with the frame cryptor in Google WebRTC, whose format is not SFrame.
    @Test("a camera of a phone on 1.x opens, and that phone is answered in its own format", .timeLimit(.minutes(1)))
    func olderPhone() async throws {
        let call = try await FilmingClient(codecs: [.vp8], requiresFrameEncryption: true)
        let keys = EngineFrameCryptorKeyProvider(
            ratchetSalt: Data("PQSRTCFrameEncryptionSalt".utf8), ratchetWindowSize: 8, sharedKeyMode: false, failureTolerance: 32, keyRingSize: 16)
        keys.setKey(Data((0..<32).map { UInt8($0 * 7 + 1) }), with: 0, forParticipant: "bob")
        keys.setKey(Data(repeating: 1, count: 32), with: 0, forParticipant: "alice")
        let states = States()
        let sender = try #require(call.client.senders.first), receiver = try #require(call.client.receivers.first)
        let sealing = try #require(EngineFrameCryptor(factory: EnginePeerConnectionFactory(), rtpSender: sender,
                                                   participantId: "alice", algorithm: .aesGcm, keyProvider: keys))
        let opening = try #require(EngineFrameCryptor(factory: EnginePeerConnectionFactory(), rtpReceiver: receiver,
                                                   participantId: "bob", algorithm: .aesGcm, keyProvider: keys))
        opening.delegate = states
        sealing.enabled = true
        opening.enabled = true

        // Until Bob is heard, Alice sends SFrame.
        var frames = call.camera.frames.makeAsyncIterator()
        #expect(await nextEndings(5, of: &frames).contains([12, 0]) == false)

        // A keyframe that the 1.x library sealed, under the key Bob has above.
        let hex = Array("5003009d012a400040001ed1199e15b22431e15af6c9f67f5561aa57c1fbc214deca0fd26a13b0f9d1b8eb97734e1f21b93b0d00429079cf43f895e7c92137bd412137bd410c00")
        let sealed = stride(from: 0, to: hex.count, by: 2).map { UInt8(String(hex[$0...$0 + 1]), radix: 16)! }
        let bob = Task { [camera = call.camera] in
            for number in 0... {
                _ = try await camera.send(EncodedVideoFrame(codec: .vp8, bytes: .init(bytes: sealed), timestamp: .milliseconds(number * 33), isKeyframe: true))
                try await Task.sleep(for: .milliseconds(33))
            }
        }
        defer { bob.cancel() }
        #expect(await states.arrives(.ok))

        // The older format ends in the length of the nonce and the number of the key. What was
        // sealed before the change may still be on its way.
        _ = await nextEndings(20, of: &frames)
        #expect(await nextEndings(5, of: &frames) == Array(repeating: [12, 0], count: 5))
        withExtendedLifetime((sealing, opening)) {}
        await call.close()
    }

    /// The last two bytes of each of the next `count` pictures.
    private func nextEndings(_ count: Int, of frames: inout AsyncStream<MediaFrame>.AsyncIterator) async -> [[UInt8]] {
        var endings: [[UInt8]] = []
        while endings.count < count, let frame = await frames.next() {
            if case .video(let picture) = frame { endings.append(Array(picture.bytes.readableBytesView.suffix(2))) }
        }
        return endings
    }

    @Test("video is offered as H.264 first, with the others left in for a peer without it", arguments: [false, true])
    func offeredCodecs(isGroup: Bool) async throws {
        let caller = EnginePeerConnection(configuration: EnginePeerConnectionConfiguration(), delegate: nil)
        defer { caller.close() }
        _ = caller.addTransceiver(of: .video)
        var sdp = try await caller.offer(for: EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)).sdp
        let offered = try #require(EngineSdpSection.sections(of: sdp).first?.codecs)
        if isGroup {
            let session = await RTCSession(iceServers: [], username: "u", password: "p", delegate: nil)
            sdp = await ScreenShareGroupCallSDPPolicy.preprocessOutboundGroupCallOffer(session: session, rawOfferSdp: sdp, supportsVideo: true)
            await session.shutdown(with: nil)
        }
        let codecs = try #require(EngineSdpSection.sections(of: sdp).first?.codecs)
        #expect(codecs.first == "h264" && codecs == offered)
    }

    @Test("sound is offered, and answered, with its level beside it, for the SFU to see who speaks")
    func soundCarriesItsLevel() async throws {
        let none = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let caller = EnginePeerConnection(configuration: EnginePeerConnectionConfiguration(), delegate: nil)
        let callee = EnginePeerConnection(configuration: EnginePeerConnectionConfiguration(), delegate: nil)
        defer { caller.close(); callee.close() }
        _ = caller.addTransceiver(of: .audio)
        let offer = try await caller.offer(for: none)
        try await callee.setRemoteDescription(offer)
        let answer = try await callee.answer(for: none)
        for description in [offer, answer] {
            #expect(description.sdp.contains("urn:ietf:params:rtp-hdrext:ssrc-audio-level"))
        }
    }

    @Test("an offer that replaces an unanswered one keeps its sections, and its directions count")
    func secondOfferBeforeTheAnswer() async throws {
        let none = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let configuration = EnginePeerConnectionConfiguration()
        let caller = EnginePeerConnection(configuration: configuration, delegate: nil)
        let callee = EnginePeerConnection(configuration: configuration, delegate: nil)
        defer { caller.close(); callee.close() }
        let options = EngineMediaTransceiverOptions()
        options.direction = .inactive
        _ = caller.addTransceiver(of: .video)
        let screen = try #require(caller.addTransceiver(of: .video, init: options))

        let first = try await caller.offer(for: none)
        try await caller.setLocalDescription(first)
        #expect(EngineSdpSection.sections(of: first.sdp).map(\.direction) == [.sendRecv, .inactive])
        screen.setDirection(.sendOnly)
        let second = try await caller.offer(for: none)
        try await caller.setLocalDescription(second)
        #expect(EngineSdpSection.sections(of: second.sdp).map(\.mid) == ["0", "1"])
        #expect(EngineSdpSection.sections(of: second.sdp).map(\.direction) == [.sendRecv, .sendOnly])

        try await callee.setRemoteDescription(second)
        let answer = try await callee.answer(for: none)
        try await callee.setLocalDescription(answer)
        try await caller.setRemoteDescription(answer)
        let engine = screen.state.withLock { $0.engine }
        #expect(await engine?.currentDirection == .sendonly)
    }

    @Test("a change of network asks for one offer, and that offer moves the call")
    func networkChange() async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: false)
        defer { call.close() }
        #expect(try await call.connects())
        let first = try #require(call.caller.localDescription?.sdp)
        #expect(await !call.isAskedForAnOffer(within: 5))

        call.callerAddresses.withLock { $0 = ["192.0.2.2"] }
        #expect(await call.isAskedForAnOffer(within: 5))
        let second = try await call.renegotiates()
        #expect(Self.lines("a=ice-ufrag:", of: second) != Self.lines("a=ice-ufrag:", of: first))
        #expect(try await call.connects())
        #expect(await call.picturesArrive(within: 10))
        #expect(await !call.isAskedForAnOffer(within: 5))
    }

    @Test("a change of network while an offer is unanswered is told after the answer")
    func networkChangeDuringAnOffer() async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: false)
        defer { call.close() }
        #expect(try await call.connects())
        let none = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        try await call.caller.setLocalDescription(try await call.caller.offer(for: none))
        call.callerAddresses.withLock { $0 = ["192.0.2.2"] }
        #expect(await !call.isAskedForAnOffer(within: 5))
        _ = try await call.renegotiates()
        #expect(await call.isAskedForAnOffer(within: 5))
    }

    @Test("an offer that goes out again carries the address that was found meanwhile, once")
    func repeatedOfferHasCandidates() async throws {
        // A STUN server that takes its time.
        let device = try #require(try LocalAddresses.usable().first { $0.protocol == .inet }?.ipAddress)
        let server = try await NIOUDPSocket.bind(try SocketAddress(ipAddress: device, port: 0))
        let seen = try SocketAddress(ipAddress: "198.51.100.7", port: 4000)
        let serving = Task {
            for await request in server.inbound {
                guard let message = try? STUNMessage.decode(request.data) else { continue }
                try await Task.sleep(for: .milliseconds(300))
                let answer = STUNMessage(type: .bindingSuccess, transactionID: message.transactionID,
                                         attributes: [.xorMappedAddress(seen, transactionID: message.transactionID)!])
                server.send(try answer.encode(fingerprint: true), to: request.remoteAddress)
            }
        }
        defer { serving.cancel() }

        let configuration = EnginePeerConnectionConfiguration()
        configuration.iceServers = [EngineIceServer(urlStrings: ["stun:\(device):\(server.localAddress.port!)"], username: "", credential: "")]
        let caller = EnginePeerConnection(configuration: configuration, delegate: nil)
        defer { caller.close() }
        let none = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        _ = try #require(caller.addTransceiver(of: .audio))
        let first = try await caller.offer(for: none).sdp
        try await caller.setLocalDescription(EngineSessionDescription(type: .offer, sdp: first))
        #expect(!first.contains("198.51.100.7"))
        let end = ContinuousClock.now + .seconds(5)
        while caller.iceGatheringState != .complete, .now < end { try await Task.sleep(for: .milliseconds(20)) }

        let second = try await caller.offer(for: none).sdp
        #expect(second.contains("198.51.100.7"))
        #expect(Self.lines("a=ice-ufrag:", of: second) == Self.lines("a=ice-ufrag:", of: first))
        let candidates = Self.lines("a=candidate:", of: second)
        #expect(Set(candidates).count == candidates.count)
        #expect(Set(candidates).isSuperset(of: Self.lines("a=candidate:", of: first)))
        // SwiftRTC reads it as a description like any other.
        let callee = EnginePeerConnection(configuration: EnginePeerConnectionConfiguration(), delegate: nil)
        defer { callee.close() }
        try await callee.setRemoteDescription(EngineSessionDescription(type: .offer, sdp: second))
        await server.close()
    }

    @Test("a data channel the other side opens is closed again", .timeLimit(.minutes(1)))
    func dataChannelIsClosed() async throws {
        let peer = try PeerConnection(configuration: .init())
        _ = try await peer.addTransceiver(.audio)
        let channel = try await peer.createDataChannel(label: "notes")
        let candidates = Trickle()
        candidates.send = { try? await peer.addRemoteCandidate($0.sdp) }
        let callee = EnginePeerConnection(configuration: EnginePeerConnectionConfiguration(), delegate: candidates)
        try await callee.setRemoteDescription(EngineSessionDescription(type: .offer, sdp: try await peer.setLocalDescription().sdp))
        let answer = try await callee.answer(for: EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        try await callee.setLocalDescription(answer)
        try await peer.setRemoteDescription(.init(type: .answer, sdp: answer.sdp))
        candidates.start()

        var events: [DataChannel.Event] = []
        for await event in channel.events { events.append(event) }
        #expect(events == [.opened, .closed])
        #expect(callee.iceConnectionState == .connected)
        callee.close()
        await peer.close()
    }

    private static func lines(_ prefix: String, of sdp: String) -> [String] {
        sdp.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(prefix) }.map(String.init)
    }

    @Test("long track and stream names go into the description whole")
    func longNames() {
        let name = "video_" + String(repeating: "a", count: 90)
        let sdp = "v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\na=mid:1\r\na=msid:x y\r\na=sendrecv\r\n"
        let named = EnginePeerConnection.writing(["1": .init(direction: .sendOnly, trackId: name, streamIds: ["s1", "s2"])], into: sdp)
        #expect(named == "v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\na=mid:1\r\na=sendonly\r\na=msid:s1 \(name)\r\na=msid:s2 \(name)\r\n")
        let section = EngineSdpSection.sections(of: named).first
        #expect(section?.trackId == name)
        #expect(section?.streamIds == ["s1", "s2"])
    }
}

/// Thirty pictures a second.
private func filming(into source: EngineVideoSource, width: Int = 320, height: Int = 240) -> Task<Void, Never> {
    Task {
        let capturer = EngineVideoCapturer()
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixels)
        while !Task.isCancelled, let pixels {
            source.capturer(capturer, didCapture: EngineVideoFrame(
                buffer: EnginePixelBuffer(pixelBuffer: pixels), rotation: ._0, timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds)))
            try? await Task.sleep(for: .milliseconds(33))
        }
    }
}

/// A participant with a camera, and SwiftRTC as the SFU that gets its pictures.
private final class FilmingClient {
    /// The SFU's side of the camera.
    let camera: Transceiver
    private let sfu: PeerConnection
    let client: EnginePeerConnection
    private let events = Trickle()
    private let film: Task<Void, Never>
    private static let none = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    private var last = Duration.zero

    init(codecs: [VideoCodecKind] = [.h264, .vp8], requiresFrameEncryption: Bool = false) async throws {
        var options = PeerConnection.Configuration()
        options.videoCodecs = codecs
        let sfu = try PeerConnection(configuration: options)
        let configuration = EnginePeerConnectionConfiguration()
        configuration.requiresFrameEncryption = requiresFrameEncryption
        let client = EnginePeerConnection(configuration: configuration, delegate: events)
        (self.sfu, self.client) = (sfu, client)
        let source = EngineVideoSource()
        _ = try #require(client.add(EngineVideoTrack(trackId: "video_alice", source: source), streamIds: ["streamId_alice"]))
        let offer = try await client.offer(for: Self.none)
        try await client.setLocalDescription(offer)
        try await sfu.setRemoteDescription(.init(type: .offer, sdp: offer.sdp))
        camera = try #require(await sfu.transceivers.first)
        await camera.setDirection(.sendrecv)
        let answer = try await sfu.setLocalDescription()
        try await client.setRemoteDescription(EngineSessionDescription(type: .answer, sdp: answer.sdp))
        // The SFU's own candidates are in its answer.
        events.send = { try? await sfu.addRemoteCandidate($0.sdp) }
        events.start()
        film = filming(into: source)
    }

    /// An offer of the SFU's that asks for `codec`, answered by the client.
    func change(to codec: VideoCodecKind) async throws {
        try await camera.setCodecPreferences([codec])
        let offer = try await sfu.setLocalDescription()
        try await client.setRemoteDescription(EngineSessionDescription(type: .offer, sdp: offer.sdp))
        let answer = try await client.answer(for: Self.none)
        try await client.setLocalDescription(answer)
        try await sfu.setRemoteDescription(.init(type: .answer, sdp: answer.sdp))
    }

    /// The name of the client's connection in `session`.
    let id = "5b0e3a52-6c1d-4a58-9a3e-0d6a5f0c7e12"

    /// A session that holds the client's connection.
    func session() async throws -> RTCSession {
        func participant(_ name: String) throws -> Call.Participant {
            try Call.Participant(secretName: name, nickname: name, deviceId: "\(name)-device")
        }
        let session = await RTCSession(iceServers: [], username: "u", password: "p", delegate: nil)
        let keys = try await KeyManager().generateSenderIdentity(connectionId: id, secretName: "alice")
        let wrapper = EnginePeerConnectionDelegateWrapper(connectionId: id, logger: NeedleTailLogger("[FilmingClient]"),
                                                       continuation: AsyncStream<PeerConnectionNotifications?>.makeStream().continuation)
        await session.connectionManager.addConnection(RTCConnection(
            id: id, peerConnection: client, delegateWrapper: wrapper, sender: "alice", recipient: "bob",
            localKeys: keys.localKeys, symmetricKey: keys.symmetricKey, sessionIdentity: keys.sessionIdentity,
            call: try Call(sharedCommunicationId: id, sender: participant("alice"), recipients: [participant("bob")], supportsVideo: true)))
        return session
    }

    /// The next `count` pictures of the camera, sent back to it, and the time to show them.
    func sendBack(_ count: Int, keyframes: Bool = true, fromKeyframe: Bool = false) async throws {
        var sent = 0
        for await case .video(let picture) in camera.frames where picture.isKeyframe ? keyframes : !fromKeyframe || sent > 0 {
            _ = try await camera.send(picture)
            last = picture.timestamp
            sent += 1
            if sent == count { break }
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    /// One picture of these bytes, a moment after the last.
    func send(_ bytes: [UInt8]) async throws {
        last += .milliseconds(1)
        _ = try await camera.send(EncodedVideoFrame(codec: .h264, bytes: .init(bytes: bytes), timestamp: last, isKeyframe: false))
        try await Task.sleep(for: .milliseconds(20))
    }

    func close() async {
        film.cancel()
        client.close()
        await sfu.close()
    }
}

private final class AddressList: Sendable {
    private let list = Mutex<Set<String>>(["192.0.2.1"])
    func withLock<Result: Sendable>(_ body: (inout sending Set<String>) -> sending Result) -> Result { list.withLock(body) }
}

/// A camera's offer with one codec left in it, as a side without the others takes it.
private func keeping(_ codec: String, in sdp: String) -> String {
    let lines = sdp.components(separatedBy: "\r\n")
    let kept = Set(lines.filter { $0.hasPrefix("a=rtpmap:") && $0.lowercased().contains(" \(codec)/") }.map { $0.dropFirst(9).prefix { $0 != " " } })
    return lines.compactMap { line in
        if line.hasPrefix("m=video") {
            let parts = line.split(separator: " ")
            return (parts.prefix(3) + parts.dropFirst(3).filter(kept.contains)).joined(separator: " ")
        }
        for prefix in ["a=rtpmap:", "a=fmtp:", "a=rtcp-fb:"] where line.hasPrefix(prefix) {
            return kept.contains(line.dropFirst(prefix.count).prefix { $0 != " " }) ? line : nil
        }
        return line
    }.joined(separator: "\r\n")
}

/// A caller with one camera track and a callee that shows it.
private final class LoopbackCall: @unchecked Sendable {
    let caller: EnginePeerConnection
    let callee: EnginePeerConnection
    private let callerEvents = Trickle(), calleeEvents = Trickle()
    /// What the caller takes for its device's addresses.
    let callerAddresses = AddressList()
    private let screen = Screen()
    private let camera: Task<Void, Never>

    init(requiresFrameEncryption: Bool, calleeRequiresFrameEncryption: Bool? = nil, only codec: String? = nil,
         source: EngineVideoSource = EngineVideoSource(), width: Int = 320, height: Int = 240, editOffer: (String) -> String = { $0 }) async throws {
        func connection(_ encrypted: Bool, _ delegate: Trickle, _ addresses: AddressList) -> EnginePeerConnection {
            let configuration = EnginePeerConnectionConfiguration()
            configuration.requiresFrameEncryption = encrypted
            return EnginePeerConnection(configuration: configuration, delegate: delegate, addresses: { addresses.withLock { $0 } })
        }
        caller = connection(requiresFrameEncryption, callerEvents, callerAddresses)
        callee = connection(calleeRequiresFrameEncryption ?? requiresFrameEncryption, calleeEvents, AddressList())
        callerEvents.send = { [weak callee] in try? await callee?.add($0) }
        calleeEvents.send = { [weak caller] in try? await caller?.add($0) }

        camera = filming(into: source, width: width, height: height)

        let none = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        _ = try #require(caller.add(EngineVideoTrack(trackId: "video_alice", source: source), streamIds: ["streamId_alice"]))
        let raw = try await caller.offer(for: none)
        #expect(caller.signalingState == .stable)
        let offer = EngineSessionDescription(type: .offer, sdp: editOffer(raw.sdp))
        try await caller.setLocalDescription(offer)
        #expect(caller.signalingState == .haveLocalOffer)
        try await callee.setRemoteDescription(codec.map { EngineSessionDescription(type: .offer, sdp: keeping($0, in: offer.sdp)) } ?? offer)
        (callee.receivers.first?.track as? EngineVideoTrack)?.add(screen)
        let answer = try await callee.answer(for: none)
        if let codec { #expect(EngineSdpSection.sections(of: answer.sdp).first?.codecs == [codec]) }
        #expect(callee.signalingState == .haveRemoteOffer)
        try await callee.setLocalDescription(answer)
        try await caller.setRemoteDescription(answer)
        #expect(caller.signalingState == .stable)
        #expect(callee.signalingState == .stable)
        #expect(callee.receivers.first?.track?.trackId == "video_alice")
        callerEvents.start()
        calleeEvents.start()
    }

    var receivedSize: CGSize? { screen.size }

    func connects() async throws -> Bool {
        try await poll(10) { self.caller.iceConnectionState == .connected && self.callee.iceConnectionState == .connected }
    }

    /// Whether the caller's connection asks for an offer from now on.
    func isAskedForAnOffer(within seconds: Double) async -> Bool {
        let before = callerEvents.offersAskedFor
        return (try? await poll(seconds) { self.callerEvents.offersAskedFor > before }) == true
    }

    /// The caller's next offer, or its open one, answered by the callee.
    func renegotiates() async throws -> String {
        let none = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let offer = try await caller.offer(for: none)
        try await caller.setLocalDescription(offer)
        try await callee.setRemoteDescription(offer)
        let answer = try await callee.answer(for: none)
        try await callee.setLocalDescription(answer)
        try await caller.setRemoteDescription(answer)
        return offer.sdp
    }

    /// Whether a picture is shown from now on.
    func picturesArrive(within seconds: Double) async -> Bool {
        let before = screen.count
        return (try? await poll(seconds) { self.screen.count > before }) == true
    }

    func sealing(as participant: String, _ keys: EngineFrameCryptorKeyProvider) throws -> EngineFrameCryptor {
        let sender = try #require(caller.senders.first)
        let cryptor = try #require(EngineFrameCryptor(factory: EnginePeerConnectionFactory(), rtpSender: sender,
                                                   participantId: participant, algorithm: .aesGcm, keyProvider: keys))
        cryptor.enabled = true
        return cryptor
    }

    func opening(from participant: String, _ keys: EngineFrameCryptorKeyProvider, _ states: States) throws -> EngineFrameCryptor {
        let receiver = try #require(callee.receivers.first)
        let cryptor = try #require(EngineFrameCryptor(factory: EnginePeerConnectionFactory(), rtpReceiver: receiver,
                                                   participantId: participant, algorithm: .aesGcm, keyProvider: keys))
        cryptor.delegate = states
        cryptor.enabled = true
        return cryptor
    }

    private func poll(_ seconds: Double, _ condition: () -> Bool) async throws -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while .now < end {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func close() {
        camera.cancel()
        caller.close()
        callee.close()
    }
}

/// A viewer in a group call, and SwiftRTC as the SFU that offers it the tracks of others.
private final class RelayingSFU: Sendable {
    let sfu: PeerConnection
    let viewer: EnginePeerConnection
    private let tracks = Tracks()
    var log: [String] { tracks.log }
    /// The participants' tracks the viewer holds, live or not.
    var heldTracks: [String] { viewer.transceivers.compactMap(\.receiver.track?.trackId).filter { $0.contains("_") } }

    init() async throws {
        var options = PeerConnection.Configuration()
        options.videoCodecs = [.vp8, .h264, .h265]
        sfu = try PeerConnection(configuration: options)
        viewer = EnginePeerConnection(configuration: EnginePeerConnectionConfiguration(), delegate: tracks)
        // The viewer's own sound, which stays.
        _ = try await sfu.addTransceiver(.audio, direction: .recvonly)
    }

    func relay(_ name: String) async throws -> [Transceiver] {
        var relayed: [Transceiver] = []
        for (kind, label) in [(MediaKind.audio, "audio"), (.video, "video")] {
            let section = try await sfu.addTransceiver(kind, direction: .sendonly)
            try await section.setTrack(id: "\(label)_\(name)", streamIDs: [name])
            relayed.append(section)
        }
        return relayed
    }

    /// The SFU's offer, taken and answered by the viewer. Returns the answer.
    func offer() async throws -> String {
        let offer = try await sfu.setLocalDescription()
        #expect(EngineSdpSection.sections(of: offer.sdp).count == 3)
        try await viewer.setRemoteDescription(EngineSessionDescription(type: .offer, sdp: offer.sdp))
        let answer = try await viewer.answer(for: EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        try await viewer.setLocalDescription(answer)
        return answer.sdp
    }

    func negotiate() async throws {
        try await sfu.setRemoteDescription(.init(type: .answer, sdp: try await offer()))
    }

    func close() async {
        viewer.close()
        await sfu.close()
    }
}

/// The tracks a connection reports, as they come (+) and go (-).
private final class Tracks: EnginePeerConnectionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var log: [String] { lock.withLock { entries } }

    func peerConnection(_ peerConnection: EnginePeerConnection, didAdd rtpReceiver: EngineMediaReceiver, streams: [EngineMediaStream]) {
        lock.withLock { entries.append("+\(rtpReceiver.track?.trackId ?? "")") }
    }
    func peerConnection(_ peerConnection: EnginePeerConnection, didRemove rtpReceiver: EngineMediaReceiver) {
        lock.withLock { entries.append("-\(rtpReceiver.track?.trackId ?? "")") }
    }
    func peerConnection(_ peerConnection: EnginePeerConnection, didGenerate candidate: EngineIceCandidate) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange stateChanged: EngineSignalingState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange newState: EngineIceGatheringState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange newState: EngineIceConnectionState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didChangeStandardizedIceConnectionState newState: EngineIceConnectionState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didStartReceivingOn transceiver: EngineMediaTransceiver) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didAdd stream: EngineMediaStream) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didRemove stream: EngineMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: EnginePeerConnection) {}
}

/// The states a cryptor reports.
private final class States: EngineFrameCryptorDelegate {
    private let (stream, continuation) = AsyncStream<EngineFrameCryptorState>.makeStream()

    func frameCryptor(_ frameCryptor: EngineFrameCryptor, didStateChangeWithParticipantId participantId: String, with state: EngineFrameCryptorState) {
        continuation.yield(state)
    }

    /// Whether it comes to `wanted` within ten seconds, from where the last call left off.
    func arrives(_ wanted: EngineFrameCryptorState) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { [stream] in
                for await state in stream where state == wanted { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }
}

private final class Screen: EngineVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var last: CGSize?
    private var shown = 0
    var count: Int { lock.withLock { shown } }
    var size: CGSize? { lock.withLock { last } }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: EngineVideoFrame?) {
        guard let frame else { return }
        lock.withLock {
            last = CGSize(width: Int(frame.width), height: Int(frame.height))
            shown += 1
        }
    }
}

/// Hands candidates to the other side, from `start` on.
private final class Trickle: EnginePeerConnectionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [EngineIceCandidate]? = []
    private var asked = 0
    var offersAskedFor: Int { lock.withLock { asked } }
    var send: (@Sendable (EngineIceCandidate) async -> Void)?

    func start() {
        let candidates = lock.withLock { () -> [EngineIceCandidate] in
            defer { waiting = nil }
            return waiting ?? []
        }
        for candidate in candidates { pass(candidate) }
    }

    private func pass(_ candidate: EngineIceCandidate) {
        Task { [send] in await send?(candidate) }
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didGenerate candidate: EngineIceCandidate) {
        let isWaiting = lock.withLock { () -> Bool in
            waiting?.append(candidate)
            return waiting != nil
        }
        if !isWaiting { pass(candidate) }
    }
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange stateChanged: EngineSignalingState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange newState: EngineIceGatheringState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange newState: EngineIceConnectionState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didChangeStandardizedIceConnectionState newState: EngineIceConnectionState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didStartReceivingOn transceiver: EngineMediaTransceiver) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didAdd rtpReceiver: EngineMediaReceiver, streams: [EngineMediaStream]) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didAdd stream: EngineMediaStream) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didRemove stream: EngineMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: EnginePeerConnection) { lock.withLock { asked += 1 } }
}
#endif
