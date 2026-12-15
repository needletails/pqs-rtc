#if os(iOS)
import AVKit
import Testing
import UIKit
@testable import PQSRTC

/// The system opens picture in picture by itself when the app leaves the screen, from a
/// controller that was ready before. One made while the app is leaving comes too late.
@MainActor
struct PictureInPictureAfterShareTests {
    /// The first camera session of a simulator takes many seconds to start.
    private func wait(_ what: Comment, until condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(40)
        while !condition(), .now < end { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), what)
    }

    @Test("picture in picture is ready again when a shared screen ends", .enabled(if: AVPictureInPictureController.isPictureInPictureSupported(), "an iPhone simulator has none"))
    func readyAfterSharing() async throws {
        func participant(_ name: String) throws -> Call.Participant {
            try Call.Participant(secretName: name, nickname: name, deviceId: "\(name)-device")
        }
        let id = "7a1c2e94-0b7f-4f0e-8a55-2f6f0c1d9b10"
        let call = try Call(sharedCommunicationId: id, sender: participant("alice"), recipients: [participant("bob")], supportsVideo: true)
        let session = await RTCSession(iceServers: [], username: "u", password: "p", delegate: nil)
        await session.callState.createStreams(with: call)

        let screen = VideoCallViewController(session: session)
        screen.loadViewIfNeeded()
        screen.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        screen.viewDidAppear(false)
        await session.callState.transition(to: .connected(.outbound(.video), call))
        try await wait("the call's picture is there") { screen.pipController != nil }

        await session.notifyLocalScreenShareChanged(isSharing: true)
        try await wait("not while sharing") { screen.pipController == nil }
        await session.notifyLocalScreenShareChanged(isSharing: false)
        try await wait("ready after sharing") { screen.pipController != nil }
        await session.callState.transition(to: .ended(.userInitiated, call))
    }
}
#endif
