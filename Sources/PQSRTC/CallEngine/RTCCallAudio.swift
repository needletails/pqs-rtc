//
//  RTCCallAudio.swift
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

#if !os(Android)
import AVFoundation
import NeedleTailLogger
import SwiftRTC
import Synchronization

/// The device's microphone and speaker for every call of this process. They run while a
/// connected call uses them and, on iOS with `useManualAudio`, only while the host has
/// them enabled (CallKit's activation).
final class RTCCallAudio: Sendable {
    static let shared = RTCCallAudio()

    private struct State {
        var users: Set<ObjectIdentifier> = []
        var listeners: [Int: AsyncStream<AudioFrame>.Continuation] = [:]
        var nextListener = 0
        var isReading = false
        var isRunning = false
    }

    private let audio = CallAudio()
    private let state = Mutex(State())
    /// Starting and stopping the audio unit blocks; here it happens in order, off the caller.
    private let queue = DispatchQueue(label: "pqs-rtc.call-audio")
    private let logger = NeedleTailLogger("[RTCCallAudio]")

    var isVoiceProcessingBypassed: Bool {
        get { audio.isVoiceProcessingBypassed }
        set { audio.isVoiceProcessingBypassed = newValue }
    }

    func makePlayer() -> CallAudio.Player { audio.makePlayer() }

    /// The captured sound, screen-share sound mixed in, until the stream is dropped.
    func microphone() -> AsyncStream<AudioFrame> {
        let (stream, continuation) = AsyncStream.makeStream(of: AudioFrame.self, bufferingPolicy: .bufferingNewest(50))
        let (id, startsReading) = state.withLock { state in
            state.nextListener += 1
            state.listeners[state.nextListener] = continuation
            defer { state.isReading = true }
            return (state.nextListener, !state.isReading)
        }
        continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.listeners[id] = nil } }
        if startsReading { read() }
        return stream
    }

    func begin(for user: AnyObject) {
        state.withLock { _ = $0.users.insert(ObjectIdentifier(user)) }
        update()
    }

    func end(for user: ObjectIdentifier) {
        guard state.withLock({ $0.users.remove(user) }) != nil else { return }
        update()
    }

    /// Starts or stops the devices after a change of what calls or the host want.
    func update() {
        queue.async { [self] in
            var wanted = state.withLock { !$0.users.isEmpty }
#if os(iOS)
            let session = RTCAudioSession.sharedInstance()
            if session.useManualAudio, !session.isAudioEnabled { wanted = false }
#endif
            guard wanted != state.withLock({ $0.isRunning }) else { return }
            do {
                if wanted {
#if os(iOS)
                    if !session.useManualAudio { try session.activateForCall() }
#endif
                    try audio.start()
                } else {
                    audio.stop()
#if os(iOS)
                    if !session.useManualAudio { try? session.setActive(false) }
#endif
                }
                state.withLock { $0.isRunning = wanted }
            } catch {
                logger.log(level: .error, message: "Failed to start call audio: \(error)")
            }
        }
    }

    private func read() {
        let microphone = audio.microphone
        Task { [weak self] in
            let processor = RTCSession.screenShareSystemAudioProcessor
            var format = (sampleRate: 0, channels: 0)
            for await var sound in microphone {
                if format != (sound.sampleRate, sound.channels) {
                    format = (sound.sampleRate, sound.channels)
                    processor.audioProcessingInitialize(sampleRate: sound.sampleRate, channels: sound.channels)
                }
                sound.samples = Self.process(sound, with: processor)
                guard let self else { return }
                for listener in self.state.withLock({ Array($0.listeners.values) }) { listener.yield(sound) }
            }
        }
    }

    /// The processor works on one run of floats per channel, at 16-bit full scale.
    static func process(_ sound: AudioFrame, with processor: ScreenShareSystemAudioCapturePostProcessor) -> [Int16] {
        let channels = sound.channels, frames = sound.sampleCount
        guard channels > 0, frames > 0 else { return sound.samples }
        var planar = [Float](repeating: 0, count: channels * frames)
        for index in 0..<channels * frames {
            planar[index % channels * frames + index / channels] = Float(sound.samples[index])
        }
        planar.withUnsafeMutableBufferPointer { buffer in
            processor.processCaptureAudio(frames: frames, channels: channels) { buffer.baseAddress! + $0 * frames }
        }
        return (0..<channels * frames).map { Int16(clamping: Int(planar[$0 % channels * frames + $0 / channels].rounded())) }
    }
}

#if os(iOS)
/// The category, mode and options a call's audio runs with when the host does not manage
/// the session itself.
public final class RTCAudioSessionConfiguration: @unchecked Sendable {
    public var category = AVAudioSession.Category.playAndRecord.rawValue
    public var mode = AVAudioSession.Mode.voiceChat.rawValue
    public var categoryOptions: AVAudioSession.CategoryOptions = [.allowBluetoothHFP]

    private static let current = Mutex((category: AVAudioSession.Category.playAndRecord.rawValue,
                                        mode: AVAudioSession.Mode.voiceChat.rawValue,
                                        options: AVAudioSession.CategoryOptions.allowBluetoothHFP))

    /// A copy of the configuration calls use; `setWebRTC` puts a changed one into use.
    public static func webRTC() -> RTCAudioSessionConfiguration {
        let copy = RTCAudioSessionConfiguration()
        (copy.category, copy.mode, copy.categoryOptions) = current.withLock { $0 }
        return copy
    }

    public static func setWebRTC(_ configuration: RTCAudioSessionConfiguration) {
        let values = (configuration.category, configuration.mode, configuration.categoryOptions)
        current.withLock { $0 = values }
    }
}

/// The shared `AVAudioSession` with the call's own switches: who activates it
/// (`useManualAudio`) and whether the microphone and speaker may run (`isAudioEnabled`).
public final class RTCAudioSession: NSObject, @unchecked Sendable {
    private static let shared = RTCAudioSession()
    public static func sharedInstance() -> RTCAudioSession { shared }

    private let session = AVAudioSession.sharedInstance()
    private let configurationLock = NSRecursiveLock()
    private let switches = Mutex((manual: false, enabled: false, active: false))

    private override init() {}

    public func lockForConfiguration() { configurationLock.lock() }
    public func unlockForConfiguration() { configurationLock.unlock() }

    /// The host activates the session and says when audio may run with `isAudioEnabled`.
    public var useManualAudio: Bool {
        get { switches.withLock { $0.manual } }
        set {
            switches.withLock { $0.manual = newValue }
            RTCCallAudio.shared.update()
        }
    }

    public var isAudioEnabled: Bool {
        get { switches.withLock { $0.enabled } }
        set {
            switches.withLock { $0.enabled = newValue }
            RTCCallAudio.shared.update()
        }
    }

    public var isActive: Bool { switches.withLock { $0.active } }
    public var category: String { session.category.rawValue }
    public var mode: String { session.mode.rawValue }
    public var categoryOptions: AVAudioSession.CategoryOptions { session.categoryOptions }
    public var currentRoute: AVAudioSessionRouteDescription { session.currentRoute }

    public func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        try session.setCategory(category, mode: mode, options: options)
    }

    public func setActive(_ active: Bool) throws {
        try session.setActive(active, options: active ? [] : .notifyOthersOnDeactivation)
        switches.withLock { $0.active = active }
    }

    public func overrideOutputAudioPort(_ port: AVAudioSession.PortOverride) throws {
        try session.overrideOutputAudioPort(port)
    }

    /// CallKit activated the session.
    public func audioSessionDidActivate(_ session: AVAudioSession) {
        switches.withLock { $0.active = true }
    }

    /// CallKit deactivated the session.
    public func audioSessionDidDeactivate(_ session: AVAudioSession) {
        switches.withLock { $0.active = false }
    }

    func activateForCall() throws {
        let configuration = RTCAudioSessionConfiguration.webRTC()
        lockForConfiguration()
        defer { unlockForConfiguration() }
        try setCategory(.init(rawValue: configuration.category), mode: .init(rawValue: configuration.mode), options: configuration.categoryOptions)
        try setActive(true)
    }
}
#endif
#endif
