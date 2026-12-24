#if os(iOS) || os(macOS)
import AVFoundation
import CoreImage
@preconcurrency import Metal
import Synchronization
import Testing
@testable import PQSRTC

/// Pictures are scaled once, to the pixels they are shown in. Made in points they were a third
/// of a phone's pixels each way, and the screen stretched them: blurred, whatever had arrived.
@Suite(.serialized)
struct RemotePictureSharpnessTests {
    private final class View: BufferToMetalDelegate {
        let pixels: CGSize?
        private let size = Mutex<CGSize?>(nil)
        init(pixels: CGSize?) { self.pixels = pixels }
        @MainActor func currentDrawableSize() -> CGSize? { pixels }
        @MainActor var mirrorsPicture = false
        func passTexture(texture: any MTLTexture) async throws { size.withLock { $0 = CGSize(width: texture.width, height: texture.height) } }

        func given() async throws -> CGSize? {
            for _ in 0..<100 where size.withLock({ $0 == nil }) { try await Task.sleep(for: .milliseconds(50)) }
            return size.withLock { $0 }
        }
    }

    @Test("a picture is made in the view's pixels, or in points before the view is on screen",
          arguments: [(CGSize(width: 1_170, height: 2_532), CGSize(width: 1_170, height: 2_532)), (nil, CGSize(width: 390, height: 844))] as [(CGSize?, CGSize)])
    func textureSize(pixels: CGSize?, expected: CGSize) async throws {
        let view = View(pixels: pixels)
        let renderer = await SampleBufferViewRenderer(layerBox: .init(layer: AVSampleBufferDisplayLayer()), ciContext: CIContext(),
                                                      bounds: CGRect(x: 0, y: 0, width: 390, height: 844))
        await renderer.setDelegate(view)
        await renderer.startStream()
        renderer.passPause(false)
        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        CVPixelBufferCreate(nil, 360, 640, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &created)
        let pixelBuffer = try #require(created)
        for index in 0..<3 {
            renderer.rtcVideoRenderWrapper.renderFrame(EngineVideoFrame(buffer: EnginePixelBuffer(pixelBuffer: pixelBuffer), rotation: ._0,
                                                                     timeStampNs: Int64(index) * 33_000_000))
        }
        #expect(try await view.given() == expected)
        await renderer.shutdown()
    }
}
#endif
