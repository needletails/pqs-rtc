import Foundation
@testable import PQSRTC

/// A caller with a camera track, which films nothing, and a callee: over this Mac's own network, without a server.
final class OpenCall: Sendable {
    private let caller: EnginePeerConnection
    private let callee: EnginePeerConnection
    private let callerEvents = Events(), calleeEvents = Events()

    init() {
        caller = EnginePeerConnection(configuration: EnginePeerConnectionConfiguration(), delegate: callerEvents)
        callee = EnginePeerConnection(configuration: EnginePeerConnectionConfiguration(), delegate: calleeEvents)
    }

    /// Offer, answer and addresses, until both sides are connected.
    func connect() async throws {
        let none = EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard caller.add(EngineVideoTrack(trackId: "video_alice", source: EngineVideoSource()), streamIds: ["alice"]) != nil else {
            throw NotConnected()
        }
        let offer = try await caller.offer(for: none)
        try await caller.setLocalDescription(offer)
        try await callee.setRemoteDescription(offer)
        let answer = try await callee.answer(for: none)
        try await callee.setLocalDescription(answer)
        try await caller.setRemoteDescription(answer)

        let (caller, callee, callerEvents, calleeEvents) = (caller, callee, callerEvents, calleeEvents)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { for await candidate in callerEvents.candidates { try? await callee.add(candidate) } }
            group.addTask { for await candidate in calleeEvents.candidates { try? await caller.add(candidate) } }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw NotConnected()
            }
            group.addTask {
                try await callerEvents.connected()
                try await calleeEvents.connected()
            }
            // The first to end is one of the last two: addresses go on coming.
            _ = try await group.next()
            group.cancelAll()
        }
    }

    func close() {
        caller.close()
        callee.close()
    }
}

struct NotConnected: Error {}

/// What one side reports: its addresses, and that it is connected.
private final class Events: EnginePeerConnectionDelegate, Sendable {
    let candidates: AsyncStream<EngineIceCandidate>
    private let candidate: AsyncStream<EngineIceCandidate>.Continuation
    private let states: AsyncStream<EngineIceConnectionState>
    private let state: AsyncStream<EngineIceConnectionState>.Continuation

    init() {
        (candidates, candidate) = AsyncStream.makeStream()
        (states, state) = AsyncStream.makeStream()
    }

    func connected() async throws {
        for await state in states where state == .connected || state == .completed { return }
        throw NotConnected()
    }

    func peerConnection(_ peerConnection: EnginePeerConnection, didGenerate candidate: EngineIceCandidate) { self.candidate.yield(candidate) }
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange newState: EngineIceConnectionState) { state.yield(newState) }
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange stateChanged: EngineSignalingState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didChange newState: EngineIceGatheringState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didChangeStandardizedIceConnectionState newState: EngineIceConnectionState) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didStartReceivingOn transceiver: EngineMediaTransceiver) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didAdd rtpReceiver: EngineMediaReceiver, streams: [EngineMediaStream]) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didAdd stream: EngineMediaStream) {}
    func peerConnection(_ peerConnection: EnginePeerConnection, didRemove stream: EngineMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: EnginePeerConnection) {}
}
