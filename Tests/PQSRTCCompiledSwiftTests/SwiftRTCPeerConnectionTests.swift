import CoreVideo
import Foundation
import Testing
@testable import PQSRTC

#if !os(Android)
/// Two connections over this machine's network: SwiftRTC under pqs-rtc's own types.
@Suite(.serialized)
struct SwiftRTCPeerConnectionTests {
    @Test("a camera picture arrives on the other side")
    func videoArrives() async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: false)
        defer { call.close() }
        #expect(try await call.connects())
        #expect(await call.picturesArrive(within: 10))
        #expect(call.receivedSize == CGSize(width: 320, height: 240))

        let report = await withCheckedContinuation { done in call.callee.statistics { done.resume(returning: $0) } }
        let inbound = try #require(report.statistics.values.first { $0.type == "inbound-rtp" })
        #expect((inbound.values["framesDecoded"] as? NSNumber)?.intValue ?? 0 > 0)
        #expect((inbound.values["packetsReceived"] as? NSNumber)?.intValue ?? 0 > 0)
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

    @Test("an encrypted camera is shown with its sender's key, across a change of key, and not once its cryptor is off")
    func encryptedVideoArrives() async throws {
        let call = try await LoopbackCall(requiresFrameEncryption: true)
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

    private func keys() -> RTCFrameCryptorKeyProvider {
        RTCFrameCryptorKeyProvider(ratchetSalt: Data("salt".utf8), ratchetWindowSize: 8, sharedKeyMode: false, failureTolerance: 32, keyRingSize: 16)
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

    @Test("an offer that replaces an unanswered one keeps its sections, and its directions count")
    func secondOfferBeforeTheAnswer() async throws {
        let none = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let configuration = RTCConfiguration()
        let caller = RTCPeerConnection(configuration: configuration, delegate: nil)
        let callee = RTCPeerConnection(configuration: configuration, delegate: nil)
        defer { caller.close(); callee.close() }
        let options = RTCRtpTransceiverInit()
        options.direction = .inactive
        _ = caller.addTransceiver(of: .video)
        let screen = try #require(caller.addTransceiver(of: .video, init: options))

        let first = try await caller.offer(for: none)
        try await caller.setLocalDescription(first)
        #expect(RTCSdpSection.sections(of: first.sdp).map(\.direction) == [.sendRecv, .inactive])
        screen.setDirection(.sendOnly)
        let second = try await caller.offer(for: none)
        try await caller.setLocalDescription(second)
        #expect(RTCSdpSection.sections(of: second.sdp).map(\.mid) == ["0", "1"])
        #expect(RTCSdpSection.sections(of: second.sdp).map(\.direction) == [.sendRecv, .sendOnly])

        try await callee.setRemoteDescription(second)
        let answer = try await callee.answer(for: none)
        try await callee.setLocalDescription(answer)
        try await caller.setRemoteDescription(answer)
        let engine = screen.state.withLock { $0.engine }
        #expect(await engine?.currentDirection == .sendonly)
    }

    @Test("long track and stream names go into the description whole")
    func longNames() {
        let name = "video_" + String(repeating: "a", count: 90)
        let sdp = "v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\na=mid:1\r\na=msid:x y\r\na=sendrecv\r\n"
        let named = RTCPeerConnection.writing(["1": .init(direction: .sendOnly, trackId: name, streamIds: ["s1", "s2"])], into: sdp)
        #expect(named == "v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\na=mid:1\r\na=sendonly\r\na=msid:s1 \(name)\r\na=msid:s2 \(name)\r\n")
        let section = RTCSdpSection.sections(of: named).first
        #expect(section?.trackId == name)
        #expect(section?.streamIds == ["s1", "s2"])
    }
}

/// A caller with one camera track and a callee that shows it.
private final class LoopbackCall: @unchecked Sendable {
    let caller: RTCPeerConnection
    let callee: RTCPeerConnection
    private let source = RTCVideoSource()
    private let callerEvents = Trickle(), calleeEvents = Trickle()
    private let screen = Screen()
    private let camera: Task<Void, Never>

    init(requiresFrameEncryption: Bool, calleeRequiresFrameEncryption: Bool? = nil, editOffer: (String) -> String = { $0 }) async throws {
        func connection(_ encrypted: Bool, _ delegate: Trickle) -> RTCPeerConnection {
            let configuration = RTCConfiguration()
            configuration.requiresFrameEncryption = encrypted
            return RTCPeerConnection(configuration: configuration, delegate: delegate)
        }
        caller = connection(requiresFrameEncryption, callerEvents)
        callee = connection(calleeRequiresFrameEncryption ?? requiresFrameEncryption, calleeEvents)
        callerEvents.other = callee
        calleeEvents.other = caller

        let source = source
        camera = Task {
            let capturer = RTCVideoCapturer()
            var pixels: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixels)
            while !Task.isCancelled, let pixels {
                source.capturer(capturer, didCapture: RTCVideoFrame(
                    buffer: RTCCVPixelBuffer(pixelBuffer: pixels), rotation: ._0, timeStampNs: Int64(DispatchTime.now().uptimeNanoseconds)))
                try? await Task.sleep(for: .milliseconds(33))
            }
        }

        let none = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        _ = try #require(caller.add(RTCVideoTrack(trackId: "video_alice", source: source), streamIds: ["streamId_alice"]))
        let raw = try await caller.offer(for: none)
        #expect(caller.signalingState == .stable)
        let offer = RTCSessionDescription(type: .offer, sdp: editOffer(raw.sdp))
        try await caller.setLocalDescription(offer)
        #expect(caller.signalingState == .haveLocalOffer)
        try await callee.setRemoteDescription(offer)
        (callee.receivers.first?.track as? RTCVideoTrack)?.add(screen)
        let answer = try await callee.answer(for: none)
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

    /// Whether a picture is shown from now on.
    func picturesArrive(within seconds: Double) async -> Bool {
        let before = screen.count
        return (try? await poll(seconds) { self.screen.count > before }) == true
    }

    func sealing(as participant: String, _ keys: RTCFrameCryptorKeyProvider) throws -> RTCFrameCryptor {
        let sender = try #require(caller.senders.first)
        let cryptor = try #require(RTCFrameCryptor(factory: RTCPeerConnectionFactory(), rtpSender: sender,
                                                   participantId: participant, algorithm: .aesGcm, keyProvider: keys))
        cryptor.enabled = true
        return cryptor
    }

    func opening(from participant: String, _ keys: RTCFrameCryptorKeyProvider, _ states: States) throws -> RTCFrameCryptor {
        let receiver = try #require(callee.receivers.first)
        let cryptor = try #require(RTCFrameCryptor(factory: RTCPeerConnectionFactory(), rtpReceiver: receiver,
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

/// The states a cryptor reports.
private final class States: RTCFrameCryptorDelegate {
    private let (stream, continuation) = AsyncStream<RTCFrameCryptorState>.makeStream()

    func frameCryptor(_ frameCryptor: RTCFrameCryptor, didStateChangeWithParticipantId participantId: String, with state: RTCFrameCryptorState) {
        continuation.yield(state)
    }

    /// Whether it comes to `wanted` within ten seconds, from where the last call left off.
    func arrives(_ wanted: RTCFrameCryptorState) async -> Bool {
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

private final class Screen: RTCVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var last: CGSize?
    private var shown = 0
    var count: Int { lock.withLock { shown } }
    var size: CGSize? { lock.withLock { last } }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        lock.withLock {
            last = CGSize(width: Int(frame.width), height: Int(frame.height))
            shown += 1
        }
    }
}

/// Hands candidates to the other side, from `start` on.
private final class Trickle: RTCPeerConnectionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [RTCIceCandidate]? = []
    weak var other: RTCPeerConnection?

    func start() {
        let candidates = lock.withLock { () -> [RTCIceCandidate] in
            defer { waiting = nil }
            return waiting ?? []
        }
        for candidate in candidates { pass(candidate) }
    }

    private func pass(_ candidate: RTCIceCandidate) {
        Task { [other] in try? await other?.add(candidate) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let isWaiting = lock.withLock { () -> Bool in
            waiting?.append(candidate)
            return waiting != nil
        }
        if !isWaiting { pass(candidate) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChangeStandardizedIceConnectionState newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
#endif
