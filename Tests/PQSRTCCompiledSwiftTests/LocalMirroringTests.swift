#if os(iOS) || os(macOS)
import Foundation
@preconcurrency import Metal
import Testing
@testable import PQSRTC

/// "Mirror selfie camera" is about the user's own view of themself. The picture that is sent
/// was mirrored too, so the others read text backwards.
@MainActor
struct LocalMirroringTests {
    @Test("a view draws its picture mirrored only when asked", arguments: [false, true])
    func drawing(mirrored: Bool) throws {
        let view = try NTMTKView(type: .preview, contextName: "preview")
        view.mirrorsPicture = mirrored
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 2, height: 2, mipmapped: false)
        descriptor.usage = [.shaderRead, .renderTarget]
        let picture = try #require(device.makeTexture(descriptor: descriptor))
        let screen = try #require(device.makeTexture(descriptor: descriptor))
        // Black on the left, white on the right.
        let row: [UInt8] = [0, 0, 0, 255, 255, 255, 255, 255]
        picture.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: row + row, bytesPerRow: 8)

        let commands = try #require(device.makeCommandQueue()?.makeCommandBuffer())
        #expect(view.draw(picture, on: screen, with: commands))
        commands.commit()
        commands.waitUntilCompleted()

        var drawn = [UInt8](repeating: 0, count: 8)
        screen.getBytes(&drawn, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0)
        #expect((drawn[0] > 128) == mirrored, "\(drawn)")
        #expect((drawn[4] > 128) != mirrored, "\(drawn)")
    }

    /// `PreviewViewRender` opens the real camera, so this reads the source.
    @Test("what is sent is never mirrored")
    func sentPicture() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/PQSRTC/Rendering/PreviewViewRender.swift"), encoding: .utf8)
        for function in ["createCaptureSession", "applyPreferredVideoCaptureDeviceFromUserDefaults"] {
            let body = try SourceContract.sourceBody(of: function, in: source)
            #expect(body.contains("applyManualVideoMirroring(false, to: connection)"), "\(function)")
            #expect(body.contains("applyLocalVideoMirroringFromUserDefaults()"), "\(function)")
        }
        let mirroring = try SourceContract.sourceBody(of: "applyLocalVideoMirroringFromUserDefaults", in: source)
        #expect(!mirroring.contains("AVCaptureVideoDataOutput"))
        #expect(mirroring.contains("mirrorsPicture = mirrored"))
    }
}
#endif
