#if os(iOS) || os(macOS)
import AVFoundation
import CoreImage
import Synchronization
import Testing
@testable import PQSRTC

/// The preview layer is a view's own. Changed off the main thread, it makes UIKit lay the view out
/// there, and that ended the app at the start of a call ("Modifications to the layout engine must
/// not be performed from a background thread").
struct PreviewLayerThreadTests {
    /// Counts who touches the layer from where they may not.
    private final class WatchedLayer: AVCaptureVideoPreviewLayer, @unchecked Sendable {
        static let touches = Mutex<(onMain: Int, elsewhere: Int)>((0, 0))
        private static func note() {
            touches.withLock { if Thread.isMainThread { $0.onMain += 1 } else { $0.elsewhere += 1 } }
        }
        override var connection: AVCaptureConnection? { Self.note(); return super.connection }
        override var session: AVCaptureSession? {
            get { Self.note(); return super.session }
            set { Self.note(); super.session = newValue }
        }
        override var videoGravity: AVLayerVideoGravity {
            get { super.videoGravity }
            set { Self.note(); super.videoGravity = newValue }
        }
    }

    @Test("only the main thread touches the layer of the user's own picture")
    func touchesOnMain() async {
        let renderer = await MainActor.run {
            PreviewViewRender(layer: WatchedLayer(), ciContext: CIContext(), bounds: .zero)
        }
        await renderer.applyLocalVideoMirroringFromUserDefaults()
        await renderer.applyPreferredVideoCaptureDeviceFromUserDefaults()
        await renderer.stopCaptureSession()
        let touches = WatchedLayer.touches.withLock { $0 }
        #expect(touches.elsewhere == 0)
        #expect(touches.onMain > 0, "nothing looked at the layer, so this shows nothing")
    }
}
#endif
