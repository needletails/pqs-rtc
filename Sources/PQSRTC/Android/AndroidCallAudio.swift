//
//  AndroidCallAudio.swift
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

#if os(Android)
import Foundation
import SwiftRTC
import Synchronization

/// The device's microphone and speaker for every call of this process. The microphone runs
/// while a connected call uses it; the host picks the route and the audio mode.
final class RTCCallAudio: Sendable {
    static let shared = RTCCallAudio()

    private struct State {
        var users: Set<ObjectIdentifier> = []
        var listeners: [Int: AsyncStream<AudioFrame>.Continuation] = [:]
        var nextListener = 0
        var isRunning = false
    }

    private let state = Mutex(State())
    /// Opening and closing the microphone blocks; here it happens in order, off the caller.
    private let queue = DispatchQueue(label: "pqs-rtc.call-audio")

    /// One received track's way to the speaker. Android mixes the players.
    final class Player: Sendable {
        private static let count = Mutex(Int64(0))
        private let id = count.withLock { $0 += 1; return $0 }

        func play(_ sound: AudioFrame) { AndroidMediaBridge.play(sound, player: id) }

        deinit { AndroidMediaBridge.close(player: id) }
    }

    func makePlayer() -> Player { Player() }

    /// The captured sound, until the stream is dropped.
    func microphone() -> AsyncStream<AudioFrame> {
        let (stream, continuation) = AsyncStream.makeStream(of: AudioFrame.self, bufferingPolicy: .bufferingNewest(50))
        let id = state.withLock { state in
            state.nextListener += 1
            state.listeners[state.nextListener] = continuation
            return state.nextListener
        }
        continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.listeners[id] = nil } }
        return stream
    }

    func heard(_ sound: AudioFrame) {
        for listener in state.withLock({ Array($0.listeners.values) }) { listener.yield(sound) }
    }

    func begin(for user: AnyObject) {
        state.withLock { _ = $0.users.insert(ObjectIdentifier(user)) }
        update()
    }

    func end(for user: ObjectIdentifier) {
        guard state.withLock({ $0.users.remove(user) }) != nil else { return }
        update()
    }

    private func update() {
        queue.async { [self] in
            let wanted: Bool? = state.withLock { state in
                guard state.isRunning == state.users.isEmpty else { return nil }
                state.isRunning.toggle()
                return state.isRunning
            }
            switch wanted {
            case true?: AndroidMediaBridge.startMicrophone()
            case false?: AndroidMediaBridge.stopMicrophone()
            case nil: break
            }
        }
    }
}
#endif
