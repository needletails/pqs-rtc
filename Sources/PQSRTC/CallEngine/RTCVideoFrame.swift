//
//  RTCVideoFrame.swift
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

import Foundation
import SwiftRTC
#if !os(Android)
import CoreVideo

public enum RTCVideoRotation: Int, Sendable {
    case _0 = 0, _90 = 90, _180 = 180, _270 = 270
}

public protocol RTCVideoFrameBuffer: AnyObject, Sendable {
    var width: Int32 { get }
    var height: Int32 { get }
    func toI420() -> any RTCI420BufferProtocol
}

public protocol RTCI420BufferProtocol: RTCVideoFrameBuffer {
    var chromaWidth: Int32 { get }
    var chromaHeight: Int32 { get }
    var strideY: Int32 { get }
    var strideU: Int32 { get }
    var strideV: Int32 { get }
    var dataY: UnsafePointer<UInt8> { get }
    var dataU: UnsafePointer<UInt8> { get }
    var dataV: UnsafePointer<UInt8> { get }
}

/// A picture as three planes. It owns its memory, which nothing changes once the buffer
/// has been handed on.
public class RTCI420Buffer: NSObject, RTCI420BufferProtocol, @unchecked Sendable {
    public let width: Int32
    public let height: Int32
    public let strideY: Int32
    public let strideU: Int32
    public let strideV: Int32
    fileprivate let memory: UnsafeMutablePointer<UInt8>

    public init(width: Int32, height: Int32, strideY: Int32, strideU: Int32, strideV: Int32) {
        self.width = width
        self.height = height
        self.strideY = strideY
        self.strideU = strideU
        self.strideV = strideV
        let bytes = Int(strideY) * Int(height) + (Int(strideU) + Int(strideV)) * Int((height + 1) / 2)
        memory = .allocate(capacity: max(bytes, 1))
        memory.initialize(repeating: 0, count: max(bytes, 1))
    }

    public convenience init(width: Int32, height: Int32) {
        self.init(width: width, height: height, strideY: width, strideU: (width + 1) / 2, strideV: (width + 1) / 2)
    }

    deinit { memory.deallocate() }

    public var chromaWidth: Int32 { (width + 1) / 2 }
    public var chromaHeight: Int32 { (height + 1) / 2 }
    fileprivate var planeU: UnsafeMutablePointer<UInt8> { memory + Int(strideY) * Int(height) }
    fileprivate var planeV: UnsafeMutablePointer<UInt8> { planeU + Int(strideU) * Int(chromaHeight) }
    public var dataY: UnsafePointer<UInt8> { UnsafePointer(memory) }
    public var dataU: UnsafePointer<UInt8> { UnsafePointer(planeU) }
    public var dataV: UnsafePointer<UInt8> { UnsafePointer(planeV) }

    public func toI420() -> any RTCI420BufferProtocol { self }

    /// The picture of a SwiftRTC frame, in three planes whatever layout it came in.
    convenience init(_ frame: VideoFrame) {
        self.init(width: Int32(frame.width), height: Int32(frame.height))
        frame.writeI420(to: memory)
    }
}

public final class RTCMutableI420Buffer: RTCI420Buffer, @unchecked Sendable {
    public var mutableDataY: UnsafeMutablePointer<UInt8> { memory }
    public var mutableDataU: UnsafeMutablePointer<UInt8> { planeU }
    public var mutableDataV: UnsafeMutablePointer<UInt8> { planeV }
}

public final class RTCCVPixelBuffer: NSObject, RTCVideoFrameBuffer, @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer

    public init(pixelBuffer: CVPixelBuffer) { self.pixelBuffer = pixelBuffer }

    public var width: Int32 { Int32(CVPixelBufferGetWidth(pixelBuffer)) }
    public var height: Int32 { Int32(CVPixelBufferGetHeight(pixelBuffer)) }

    /// Black for a pixel format SwiftRTC does not read.
    public func toI420() -> any RTCI420BufferProtocol {
        RTCI420Buffer(VideoFrame(pixelBuffer: pixelBuffer, timestamp: .zero)
            ?? .black(width: Int(width), height: Int(height), format: .i420))
    }
}

public final class RTCVideoFrame: NSObject, Sendable {
    public let buffer: any RTCVideoFrameBuffer
    public let rotation: RTCVideoRotation
    public let timeStampNs: Int64

    public init(buffer: any RTCVideoFrameBuffer, rotation: RTCVideoRotation, timeStampNs: Int64) {
        self.buffer = buffer
        self.rotation = rotation
        self.timeStampNs = timeStampNs
    }

    public var width: Int32 { buffer.width }
    public var height: Int32 { buffer.height }

    /// The picture as SwiftRTC encodes it, upright: the rotation is applied, not signalled.
    var encoderFrame: VideoFrame? {
        let timestamp = Duration.nanoseconds(timeStampNs)
        let frame: VideoFrame
        if let pixels = buffer as? RTCCVPixelBuffer {
            guard let read = VideoFrame(pixelBuffer: pixels.pixelBuffer, timestamp: timestamp) else { return nil }
            frame = read
        } else {
            let planes = buffer.toI420()
            func plane(_ data: UnsafePointer<UInt8>, _ stride: Int32, _ rows: Int32) -> VideoFrame.Plane {
                .init(bytes: ByteBuffer(bytes: UnsafeBufferPointer(start: data, count: Int(stride) * Int(rows))), stride: Int(stride))
            }
            frame = VideoFrame(width: Int(planes.width), height: Int(planes.height), format: .i420, planes: [
                plane(planes.dataY, planes.strideY, planes.height),
                plane(planes.dataU, planes.strideU, planes.chromaHeight),
                plane(planes.dataV, planes.strideV, planes.chromaHeight),
            ], timestamp: timestamp)
        }
        return rotation == ._0 ? frame : frame.rotated(quarterTurns: rotation.rawValue / 90)
    }

    /// The same picture, shown again after `duration`.
    func later(by duration: Duration) -> RTCVideoFrame {
        RTCVideoFrame(buffer: buffer, rotation: rotation, timeStampNs: timeStampNs + Int64(duration / .nanoseconds(1)))
    }

    /// A decoded picture. Nil when no pixel buffer could be made for it.
    convenience init?(decoded frame: VideoFrame) {
        guard let pixels = try? frame.makePixelBuffer() else { return nil }
        let (seconds, attoseconds) = frame.timestamp.components
        self.init(buffer: RTCCVPixelBuffer(pixelBuffer: pixels), rotation: ._0,
                  timeStampNs: seconds * 1_000_000_000 + attoseconds / 1_000_000_000)
    }
}

protocol RTCVideoCapturerDelegate: AnyObject {
    func capturer(_ capturer: RTCVideoCapturer, didCapture frame: RTCVideoFrame)
}

class RTCVideoCapturer: NSObject {
    weak var delegate: (any RTCVideoCapturerDelegate)?

    init(delegate: any RTCVideoCapturerDelegate) { self.delegate = delegate }
    override init() {}
}
#else
/// A picture between SwiftRTC and this app's camera, screen and views: upright, and never
/// changed once made.
public final class RTCVideoFrame: NSObject, Sendable {
    let picture: VideoFrame

    init(_ picture: VideoFrame) { self.picture = picture }
    convenience init?(decoded frame: VideoFrame) { self.init(frame) }

    var encoderFrame: VideoFrame? { picture }

    /// The same picture, shown again after `duration`.
    func later(by duration: Duration) -> RTCVideoFrame {
        RTCVideoFrame(VideoFrame(width: picture.width, height: picture.height, format: picture.format, planes: picture.planes,
                                 timestamp: picture.timestamp + duration))
    }
}
#endif

protocol RTCVideoRenderer: AnyObject, Sendable {
    func setSize(_ size: CGSize)
    func renderFrame(_ frame: RTCVideoFrame?)
}

extension VideoFrame {
    /// Writes the picture as I420 without gaps: Y, then U, then V. `memory` holds
    /// width * height + 2 * chroma width * chroma height bytes.
    func writeI420(to memory: UnsafeMutableRawPointer) {
        let luma = planeSize(0), chromaWidth = (width + 1) / 2, chromaRows = (height + 1) / 2
        planes[0].bytes.withUnsafeReadableBytes { source in
            guard let source = source.baseAddress else { return }
            for row in 0..<luma.rows { memcpy(memory + row * luma.width, source + row * planes[0].stride, luma.width) }
        }
        let u = memory + luma.width * luma.rows, v = u + chromaWidth * chromaRows
        switch format {
        case .i420:
            for (plane, destination) in [(planes[1], u), (planes[2], v)] {
                plane.bytes.withUnsafeReadableBytes { source in
                    guard let source = source.baseAddress else { return }
                    for row in 0..<chromaRows { memcpy(destination + row * chromaWidth, source + row * plane.stride, chromaWidth) }
                }
            }
        case .nv12:
            let u = u.assumingMemoryBound(to: UInt8.self), v = v.assumingMemoryBound(to: UInt8.self)
            planes[1].bytes.withUnsafeReadableBytes { source in
                guard let source = source.bindMemory(to: UInt8.self).baseAddress else { return }
                for row in 0..<chromaRows {
                    let from = source + row * planes[1].stride
                    for column in 0..<chromaWidth {
                        u[row * chromaWidth + column] = from[column * 2]
                        v[row * chromaWidth + column] = from[column * 2 + 1]
                    }
                }
            }
        }
    }
}
