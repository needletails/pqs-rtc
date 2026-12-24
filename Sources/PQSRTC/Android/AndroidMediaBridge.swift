//
//  AndroidMediaBridge.swift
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
import NIOCore
import SkipBridge
@preconcurrency import SwiftJNI
import SwiftRTC
import Synchronization

/// Where the camera, screen, microphone, speaker and views (Kotlin) meet the calls (Swift).
/// Pictures and sound cross as the memory of direct byte buffers, so each crossing costs
/// one copy and no Java objects. The Kotlin half has the same name.
enum AndroidMediaBridge {
    private static let java = try! JClass(name: "pqsrtc/module/AndroidMediaBridge")
    private static let pictureMemoryMethod = java.getStaticMethodID(
        name: "pictureMemory", sig: "(Lpqsrtc/module/AndroidVideoTrack;II)Ljava/nio/ByteBuffer;")!
    private static let showPictureMethod = java.getStaticMethodID(
        name: "showPicture", sig: "(Lpqsrtc/module/AndroidVideoTrack;Ljava/nio/ByteBuffer;IIJ)V")!
    private static let playSoundMethod = java.getStaticMethodID(name: "playSound", sig: "(JLjava/nio/ByteBuffer;II)V")!
    private static let closePlayerMethod = java.getStaticMethodID(name: "closePlayer", sig: "(J)V")!
    private static let startMicrophoneMethod = java.getStaticMethodID(name: "startMicrophone", sig: "()V")!
    private static let stopMicrophoneMethod = java.getStaticMethodID(name: "stopMicrophone", sig: "()V")!

    // MARK: Pictures

    private struct Source {
        weak var source: EngineVideoSource?
    }

    private static let sources = Mutex((next: Int64(0), byId: [Int64: Source]()))

    /// The number Kotlin's camera or screen capture gives its pictures under. It counts for
    /// as long as the source lives.
    static func register(_ source: EngineVideoSource) -> Int64 {
        sources.withLock {
            $0.next += 1
            $0.byId = $0.byId.filter { $0.value.source != nil }
            $0.byId[$0.next] = Source(source: source)
            return $0.next
        }
    }

    fileprivate static func source(_ id: Int64) -> EngineVideoSource? {
        sources.withLock { $0.byId[id]?.source }
    }

    /// Shows `picture` in the views of `track`. Nothing is copied when there are none.
    static func show(_ picture: VideoFrame, on track: AndroidVideoTrack) {
        jniContext {
            let target = track.Java_peer.safePointer().toJavaParameter(options: [])
            let width = Int32(picture.width), height = Int32(picture.height)
            let buffer: JavaObjectPointer? = try? java.callStatic(method: pictureMemoryMethod, options: [], args: [
                target, width.toJavaParameter(options: []), height.toJavaParameter(options: []),
            ])
            guard let buffer, let memory = address(of: buffer) else { return }
            picture.writeI420(to: memory)
            let (seconds, attoseconds) = picture.timestamp.components
            try? java.callStatic(method: showPictureMethod, options: [], args: [
                target, buffer.toJavaParameter(options: []), width.toJavaParameter(options: []), height.toJavaParameter(options: []),
                (seconds * 1_000_000_000 + attoseconds / 1_000_000_000).toJavaParameter(options: []),
            ])
        }
    }

    // MARK: Sound

    static func startMicrophone() {
        jniContext { try? java.callStatic(method: startMicrophoneMethod, options: [], args: []) }
    }

    static func stopMicrophone() {
        jniContext { try? java.callStatic(method: stopMicrophoneMethod, options: [], args: []) }
    }

    /// Queues `sound` behind what `player` is playing. What does not fit is dropped: this
    /// never waits.
    static func play(_ sound: AudioFrame, player: Int64) {
        sound.samples.withUnsafeBytes { samples in
            guard let start = samples.baseAddress else { return }
            jniContext {
                // Kotlin only reads it, and only during the call.
                let memory = UnsafeMutableRawPointer(mutating: start)
                guard let buffer = JNI.jni.withEnv({ $0.NewDirectByteBuffer($1, memory, Int64(samples.count)) }) else { return }
                try? java.callStatic(method: playSoundMethod, options: [], args: [
                    player.toJavaParameter(options: []), buffer.toJavaParameter(options: []),
                    Int32(sound.sampleRate).toJavaParameter(options: []), Int32(sound.channels).toJavaParameter(options: []),
                ])
            }
        }
    }

    static func close(player: Int64) {
        jniContext { try? java.callStatic(method: closePlayerMethod, options: [], args: [player.toJavaParameter(options: [])]) }
    }

    fileprivate static func address(of buffer: JavaObjectPointer) -> UnsafeMutableRawPointer? {
        JNI.jni.withEnv { $0.GetDirectBufferAddress($1, buffer) }
    }
}

extension AndroidCallMedia: AndroidCapture {
    func startCamera(useFrontCamera: Bool, into source: EngineVideoSource) {
        let generation = currentCameraGeneration(), id = AndroidMediaBridge.register(source)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = self.startCamera(useFrontCamera: useFrontCamera, source: id, generation: generation)
        }
    }

    func startScreen(width: Int, height: Int, fps: Int, into source: EngineVideoSource) {
        let generation = currentScreenGeneration(), id = AndroidMediaBridge.register(source)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = self.startScreen(width: width, height: height, fps: fps, source: id, generation: generation)
        }
    }
}

extension EngineVideoTrack {
    var isLiveVideoTrack: Bool { readyState == .live }
    var trackIdIfAvailable: String? { isLiveVideoTrack ? trackId : nil }
}

extension EngineAudioTrack {
    var trackIdIfAvailable: String? { readyState == .live ? trackId : nil }
}

// The views take the Kotlin side of a track.

extension AndroidPreviewCaptureView {
    func attach(_ track: EngineVideoTrack) { attach(track.surface.track) }
    func detach(_ track: EngineVideoTrack) { detach(track.surface.track) }
}

extension AndroidSampleCaptureView {
    @discardableResult
    func attach(_ track: EngineVideoTrack) -> Bool { attach(track.surface.track) }
    func detach(_ track: EngineVideoTrack) { detach(track.surface.track) }
    func applyPendingLiveWrapperRebindIfEligible(track: EngineVideoTrack, forceApply: Bool = false) -> Bool {
        applyPendingLiveWrapperRebindIfEligible(track: track.surface.track, forceApply: forceApply)
    }
    func attachedTrackSharesRendererSink(with track: EngineVideoTrack) -> Bool {
        attachedTrackSharesRendererSink(with: track.surface.track)
    }
    func participantRendererAttachProbeFlags(with track: EngineVideoTrack) -> Int {
        participantRendererAttachProbeFlags(with: track.surface.track)
    }
}

/// A track as the Kotlin views hold it.
final class AndroidVideoSurface: EngineVideoRenderer, Sendable {
    let track: AndroidVideoTrack

    init(trackId: String) { track = AndroidVideoTrack(trackId: trackId) }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: EngineVideoFrame?) {
        guard let frame else { return }
        AndroidMediaBridge.show(frame.picture, on: track)
    }

    /// Views stop treating the track as live.
    func end() { track.end() }
}

/// A camera or screen picture, upright, in one buffer whose rows are all `stride` bytes:
/// the luma rows, then the chroma rows with U in their left half and V in their right.
@_cdecl("Java_pqsrtc_module_AndroidMediaBridge_capturedPicture")
func AndroidMediaBridge_capturedPicture(_ env: JNIEnvPointer, _ type: JavaObjectPointer?, _ source: Int64, _ buffer: JavaObjectPointer,
                                        _ stride: Int32, _ width: Int32, _ height: Int32, _ timestampNs: Int64) {
    guard let source = AndroidMediaBridge.source(source), let memory = AndroidMediaBridge.address(of: buffer) else { return }
    let stride = Int(stride), width = Int(width), height = Int(height)
    let lumaBytes = stride * height, chromaBytes = stride * ((height + 1) / 2)
    var bytes = ByteBuffer()
    bytes.writeBytes(UnsafeRawBufferPointer(start: memory, count: lumaBytes + chromaBytes))
    // V's last row ends half a stride past the buffer.
    bytes.writeRepeatingByte(0, count: stride / 2)
    guard let y = bytes.getSlice(at: 0, length: lumaBytes), let u = bytes.getSlice(at: lumaBytes, length: chromaBytes),
          let v = bytes.getSlice(at: lumaBytes + stride / 2, length: chromaBytes) else { return }
    source.deliver(EngineVideoFrame(VideoFrame(width: width, height: height, format: .i420, planes: [
        .init(bytes: y, stride: stride), .init(bytes: u, stride: stride), .init(bytes: v, stride: stride),
    ], timestamp: .nanoseconds(timestampNs))))
}

/// 16-bit samples from the microphone.
@_cdecl("Java_pqsrtc_module_AndroidMediaBridge_capturedSound")
func AndroidMediaBridge_capturedSound(_ env: JNIEnvPointer, _ type: JavaObjectPointer?, _ buffer: JavaObjectPointer,
                                      _ count: Int32, _ sampleRate: Int32, _ timestampNs: Int64) {
    guard let memory = AndroidMediaBridge.address(of: buffer) else { return }
    let samples = UnsafeBufferPointer(start: memory.assumingMemoryBound(to: Int16.self), count: Int(count))
    EngineAudio.shared.heard(AudioFrame(sampleRate: Int(sampleRate), channels: 1, samples: Array(samples), timestamp: .nanoseconds(timestampNs)))
}
#endif
