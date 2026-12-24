//
//  EngineVideoCaptureWrapper.swift
//  pqs-rtc
//
//  Created by Cole M on 1/11/25.
//
//  Copyright (c) 2025 NeedleTails Organization.
//
//  This project is licensed under the MIT License.
//
//  See the LICENSE file for more information.
//
//
//  This file is part of the PQSRTC SDK, which provides
//  Frame Encrypted VoIP Capabilities
//

#if os(iOS) || os(macOS)
import AVFoundation
import NeedleTailLogger
final class EngineVideoCaptureWrapper: EngineVideoCapturer, @unchecked Sendable {
    
    private let lock = NSLock()
    private var nanoseconds: Float64 = 0
    private let kNanosecondsPerSecond: Float64 = 1000000000
    private var capturedFrameCount: UInt64 = 0
    private var lastCaptureUptimeNanoseconds: UInt64 = 0
    
    override internal init(delegate: EngineVideoCapturerDelegate) {
        super.init(delegate: delegate)
    }
    
    func passCapture(
        pixelBuffer: CVPixelBuffer,
        captureSession: AVCaptureSession,
        sampleBuffer: CMSampleBuffer,
        connection: AVCaptureConnection,
        rotation: EngineVideoRotation
    ) {
        lock.lock()
        defer {
            lock.unlock()
        }
        let timeStampNs = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) * kNanosecondsPerSecond
        let rtcPixelBuffer = EnginePixelBuffer(pixelBuffer: pixelBuffer)
        let rtcVideoFrame = EngineVideoFrame(buffer: rtcPixelBuffer, rotation: rotation, timeStampNs: Int64(timeStampNs))
        self.delegate?.capturer(self, didCapture: rtcVideoFrame)
        capturedFrameCount &+= 1
        lastCaptureUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
    }

    func updateCaptureDelegate(_ delegate: EngineVideoCapturerDelegate) {
        lock.lock()
        defer {
            lock.unlock()
        }
        self.delegate = delegate
    }

    func captureTelemetrySnapshot() -> (capturedFrameCount: UInt64, lastCaptureUptimeNanoseconds: UInt64) {
        lock.lock()
        defer {
            lock.unlock()
        }
        return (capturedFrameCount, lastCaptureUptimeNanoseconds)
    }
}
#endif
