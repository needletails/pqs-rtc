//
//  EngineVideoRenderWrapper.swift
//  pqs-rtc
//
//  Created by Cole M on 4/1/24.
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

#if !os(Android)
import AVFoundation
import CoreFoundation
import CoreVideo
import NeedleTailLogger

final class EngineVideoRenderWrapper: NSObject, EngineVideoRenderer, @unchecked Sendable {
    
    let id: String
    let needsRendering: Bool
    private let lock = NSLock()
    var frameOutput: (@Sendable (EngineVideoFrame?) -> Void)?
    private let logger: NeedleTailLogger
    
    init(id: String, needsRendering: Bool = true) {
        self.id = id
        self.needsRendering = needsRendering
        self.logger = NeedleTailLogger("[EngineVideoRenderWrapper:\(id)]")
    }

    func renderFrame(_ frame: EngineVideoFrame?) {
        if needsRendering {
            lock.lock()
            defer { lock.unlock() }
            frameOutput?(makeRenderSafeFrameCopy(frame))
        }
    }
    
    func setSize(_ size: CGSize) {}

    /// Produces a frame whose pixel planes remain valid after this method returns.
    ///
    /// **Why this exists:** WebRTC’s decoder often **reuses the same backing memory** for successive
    /// decoded frames. `EngineVideoRenderer.renderFrame` is synchronous; as soon as it returns, the
    /// implementation is free to overwrite those bytes for the next frame. Our pipeline **captures**
    /// the `EngineVideoFrame` and processes it on **actors / async tasks** (Metal, sample-buffer enqueue,
    /// etc.), so without a copy we were sometimes sampling **stale or partially updated** planes.
    ///
    /// That showed up as severe image corruption on the receive path (e.g. **green tint**, blocky
    /// **macroblocking**, wrong colors) because chroma/luma no longer matched a coherent frame.
    ///
    /// **Mitigation:** copy on the WebRTC callback thread *before* yielding to async consumers.
    /// NV12/CVPixelBuffer frames are plane-copied (cheaper than I420 conversion + triple-memcpy).
    private func makeRenderSafeFrameCopy(_ frame: EngineVideoFrame?) -> EngineVideoFrame? {
        guard let frame else { return nil }

        if let cvBuffer = frame.buffer as? EnginePixelBuffer,
           let copied = copyPixelBuffer(cvBuffer.pixelBuffer) {
            return EngineVideoFrame(
                buffer: EnginePixelBuffer(pixelBuffer: copied),
                rotation: frame.rotation,
                timeStampNs: frame.timeStampNs
            )
        }

        let i420Buffer = frame.buffer.toI420()

        let copiedBuffer = EngineMutableI420Buffer(
            width: i420Buffer.width,
            height: i420Buffer.height,
            strideY: i420Buffer.strideY,
            strideU: i420Buffer.strideU,
            strideV: i420Buffer.strideV
        )

        let yHeight = Int(i420Buffer.height)
        let chromaHeight = Int(i420Buffer.chromaHeight)
        let yBytes = Int(i420Buffer.strideY) * yHeight
        let uBytes = Int(i420Buffer.strideU) * chromaHeight
        let vBytes = Int(i420Buffer.strideV) * chromaHeight

        memcpy(copiedBuffer.mutableDataY, i420Buffer.dataY, yBytes)
        memcpy(copiedBuffer.mutableDataU, i420Buffer.dataU, uBytes)
        memcpy(copiedBuffer.mutableDataV, i420Buffer.dataV, vBytes)

        return EngineVideoFrame(
            buffer: copiedBuffer,
            rotation: frame.rotation,
            timeStampNs: frame.timeStampNs
        )
    }

    private func copyPixelBuffer(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let pixelFormat = CVPixelBufferGetPixelFormatType(source)
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]

        var destination: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            pixelFormat,
            attributes as CFDictionary,
            &destination
        )
        guard status == kCVReturnSuccess, let destination else { return nil }

        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
            CVPixelBufferUnlockBaseAddress(destination, [])
        }

        if CVPixelBufferIsPlanar(source) {
            for plane in 0..<CVPixelBufferGetPlaneCount(source) {
                copyRows(
                    from: CVPixelBufferGetBaseAddressOfPlane(source, plane),
                    sourceBytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(source, plane),
                    to: CVPixelBufferGetBaseAddressOfPlane(destination, plane),
                    destinationBytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(destination, plane),
                    rows: CVPixelBufferGetHeightOfPlane(source, plane)
                )
            }
        } else {
            copyRows(
                from: CVPixelBufferGetBaseAddress(source),
                sourceBytesPerRow: CVPixelBufferGetBytesPerRow(source),
                to: CVPixelBufferGetBaseAddress(destination),
                destinationBytesPerRow: CVPixelBufferGetBytesPerRow(destination),
                rows: height
            )
        }

        return destination
    }

    /// Copies row by row: CoreVideo picks the destination's row padding, which can differ from the source's.
    private func copyRows(
        from src: UnsafeRawPointer?,
        sourceBytesPerRow: Int,
        to dst: UnsafeMutableRawPointer?,
        destinationBytesPerRow: Int,
        rows: Int
    ) {
        guard let src, let dst else { return }
        let rowBytes = min(sourceBytesPerRow, destinationBytesPerRow)
        for row in 0..<rows {
            memcpy(dst + row * destinationBytesPerRow, src + row * sourceBytesPerRow, rowBytes)
        }
    }
}
#endif
