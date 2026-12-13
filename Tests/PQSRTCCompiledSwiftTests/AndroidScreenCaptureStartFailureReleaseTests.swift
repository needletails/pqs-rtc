import Foundation
import Testing

@testable import PQSRTC

/// Android screen capture start opens three things before it stores anything: the media-projection
/// foreground service, a `SurfaceTextureHelper` (a handler thread plus an EGL context) and the
/// `ScreenCapturerAndroid`, whose `startCapture` takes the MediaProjection. A start that throws
/// after that (no consent intent left to consume, or the SecurityException MediaProjection raises
/// on API 34+) never reaches the store, so nothing later can release them: `stopScreenCapture`
/// only sees stored state. And the service returns START_STICKY, so after process death Android
/// restarts it into `startForeground(MEDIA_PROJECTION)` with no projection behind it.
/// Both files are `#if SKIP`, so this pins the source shape.
@Suite(.serialized)
struct AndroidScreenCaptureStartFailureReleaseTests {
    @Test("Android screen capture service is not restarted after process death")
    func screenCaptureServiceIsNotSticky() throws {
        let service = try source("Sources/PQSRTC/Android/AndroidScreenCaptureService.swift")
        let body = try SourceContract.sourceBody(of: "onStartCommand(", in: service)

        #expect(
            !body.contains("Service.START_STICKY"),
            "a restarted service calls startForeground(MEDIA_PROJECTION) with no projection"
        )
        #expect(body.contains("android.app.Service.START_NOT_STICKY"))
    }

    private func source(_ relativePath: String) throws -> String {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: packageRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }
}
