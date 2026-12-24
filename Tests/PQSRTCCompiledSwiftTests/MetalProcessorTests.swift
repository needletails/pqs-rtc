#if os(iOS) || os(macOS)
import CoreVideo
import Foundation
@preconcurrency import Metal
import Testing
@testable import PQSRTC

/// Runs call frames through the real Metal pipeline and reads the pixels back. The expected
/// colors are BT.709 video range, the format decoded WebRTC frames arrive in.
@Suite(.serialized)
struct MetalProcessorTests {
    /// Saturated red in BT.709 video range.
    private static let red = (y: UInt8(63), u: UInt8(102), v: UInt8(240))

    @Test("an NV12 frame keeps its BT.709 color")
    func nv12Color() async throws {
        let frame = try Self.nv12Frame(width: 64, height: 48, color: Self.red)
        let processor = MetalProcessor()
        let info = await processor.createSize(
            for: .none,
            originalSize: CGSize(width: 64, height: 48),
            desiredSize: CGSize(width: 64, height: 48))
        let texture = try await processor.createMetalImage(
            fromPixelBuffer: frame,
            parentBounds: CGSize(width: 64, height: 48),
            scaleInfo: info,
            aspectRatio: 64.0 / 48.0)
        Self.expectRed(Self.centerPixel(of: texture))
    }

    @Test("an I420 frame keeps its BT.709 color and is scaled to the view")
    func i420ColorAndSize() async throws {
        let buffer = Self.i420Frame(width: 64, height: 48, color: Self.red)
        let processor = MetalProcessor()
        let view = CGSize(width: 32, height: 24)
        let info = await processor.createSize(
            for: .aspectFill,
            originalSize: CGSize(width: 64, height: 48),
            desiredSize: view)
        let texture = try await processor.createMetalImage(
            fromI420Buffer: buffer,
            parentBounds: view,
            scaleInfo: info,
            aspectRatio: 64.0 / 48.0)
        #expect(texture.width == 32)
        #expect(texture.height == 24)
        Self.expectRed(Self.centerPixel(of: texture))
    }

    @Test("every shader the processor and the view ask for is in the library")
    func shadersArePresent() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let library = try MetalProcessor.makeShaderLibrary(device: device)
        for name in ["ycbcrToRGBKernel", "ycbcrToRgb", "i420ToRgb", "mapTexture", "displayTexture"] {
            #expect(library.makeFunction(name: name) != nil, "\(name)")
        }
    }

    @Test("aspect fill uses the larger axis scale")
    func aspectFill() async {
        let processor = MetalProcessor()
        let landscapeIntoPortrait = await processor.createSize(
            for: .aspectFill,
            originalSize: CGSize(width: 640, height: 360),
            desiredSize: CGSize(width: 390, height: 844))
        #expect(landscapeIntoPortrait.size.height == 844)
        #expect(landscapeIntoPortrait.size.width > 390)

        let portraitIntoLandscape = await processor.createSize(
            for: .aspectFill,
            originalSize: CGSize(width: 360, height: 640),
            desiredSize: CGSize(width: 844, height: 390))
        #expect(portraitIntoLandscape.size.width == 844)
        #expect(portraitIntoLandscape.size.height > 390)
    }

    @Test("a portrait frame in a landscape tile is fitted by height")
    func aspectFitHorizontalClampsPortrait() async {
        let processor = MetalProcessor()
        let aspectRatio = await processor.getAspectRatio(width: 360, height: 640)
        let info = await processor.createSize(
            for: .aspectFitHorizontal,
            originalSize: CGSize(width: 360, height: 640),
            desiredSize: CGSize(width: 640, height: 360),
            aspectRatio: aspectRatio)
        #expect(info.size == CGSize(width: 202.5, height: 360))
    }

    @Test("appearance softening keeps the frame's size and format")
    func softeningKeepsFormat() async throws {
        let frame = try Self.nv12Frame(width: 128, height: 96, color: (128, 128, 128))
        let softened = try await MetalProcessor().applyAppearanceSoftening(to: frame)
        #expect(CVPixelBufferGetWidth(softened) == 128)
        #expect(CVPixelBufferGetHeight(softened) == 96)
        #expect(CVPixelBufferGetPixelFormatType(softened) == CVPixelBufferGetPixelFormatType(frame))
    }

    // MARK: - Helpers

    private static func expectRed(_ pixel: [UInt8], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(pixel[0] > 245, "red \(pixel)", sourceLocation: sourceLocation)
        #expect(pixel[1] < 10, "green \(pixel)", sourceLocation: sourceLocation)
        #expect(pixel[2] < 10, "blue \(pixel)", sourceLocation: sourceLocation)
    }

    /// RGBA bytes of the middle pixel.
    private static func centerPixel(of texture: MTLTexture) -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        texture.getBytes(
            &pixel,
            bytesPerRow: texture.width * 4,
            from: MTLRegionMake2D(texture.width / 2, texture.height / 2, 1, 1),
            mipmapLevel: 0)
        return pixel
    }

    private static func nv12Frame(
        width: Int,
        height: Int,
        color: (y: UInt8, u: UInt8, v: UInt8)
    ) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attributes as CFDictionary, &created)
        let frame = try #require(created)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(frame, 0))
        memset(luma, Int32(color.y), CVPixelBufferGetBytesPerRowOfPlane(frame, 0) * height)
        let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(frame, 1))
            .assumingMemoryBound(to: UInt8.self)
        let chromaBytes = CVPixelBufferGetBytesPerRowOfPlane(frame, 1) * CVPixelBufferGetHeightOfPlane(frame, 1)
        for index in 0..<chromaBytes {
            chroma[index] = index.isMultiple(of: 2) ? color.u : color.v
        }
        return frame
    }

    private static func i420Frame(
        width: Int32,
        height: Int32,
        color: (y: UInt8, u: UInt8, v: UInt8)
    ) -> EngineMutableI420Buffer {
        let buffer = EngineMutableI420Buffer(width: width, height: height)
        memset(buffer.mutableDataY, Int32(color.y), Int(buffer.strideY * buffer.height))
        memset(buffer.mutableDataU, Int32(color.u), Int(buffer.strideU * buffer.chromaHeight))
        memset(buffer.mutableDataV, Int32(color.v), Int(buffer.strideV * buffer.chromaHeight))
        return buffer
    }
}
#endif
