#if os(iOS)
import AVKit
import NeedleTailLogger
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

    /// In a group call it was first made while the app left the screen, and then it stayed with
    /// whom it showed: who left and came back has a new track, and the window stood still.
    @Test("in a group call, picture in picture follows who is there", .enabled(if: AVPictureInPictureController.isPictureInPictureSupported(), "an iPhone simulator has none"))
    func followsWhoIsThere() async throws {
        func participant(_ name: String) throws -> Call.Participant {
            try Call.Participant(secretName: name, nickname: name, deviceId: "\(name)-device")
        }
        let id = "conf-5b0e3a52-6c1d-4a58-9a3e-0d6a5f0c7e12"
        let call = try Call(sharedCommunicationId: id, channelWireId: "#\(id)", sender: participant("alice"),
                            recipients: [participant("bob"), participant("carol")], supportsVideo: true)
        let session = await RTCSession(iceServers: [], username: "u", password: "p", delegate: nil)
        await session.callState.createStreams(with: call)
        let peerConnection = try #require(RTCSession.factory.peerConnection(
            with: EnginePeerConnectionConfiguration(), constraints: EngineMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil), delegate: nil))
        let keys = try await KeyManager().generateSenderIdentity(connectionId: id, secretName: "alice")
        let wrapper = EnginePeerConnectionDelegateWrapper(connectionId: id, logger: NeedleTailLogger("[PictureInPicture]"),
                                                       continuation: AsyncStream<PeerConnectionNotifications?>.makeStream().continuation)
        await session.connectionManager.addConnection(RTCConnection(
            id: id, peerConnection: peerConnection, delegateWrapper: wrapper, sender: "alice", recipient: "#\(id)",
            localKeys: keys.localKeys, symmetricKey: keys.symmetricKey, sessionIdentity: keys.sessionIdentity, call: call))
        /// `name` sends their camera, or no longer does.
        func camera(of name: String, isOn: Bool) async throws {
            var connection = try #require(await session.connectionManager.findConnection(with: id))
            connection.remoteVideoTracksByParticipantId[name] = isOn ? EngineVideoTrack(trackId: "video_\(name)_\(id)") : nil
            await session.connectionManager.updateConnection(id: id, with: connection)
            await session.notifyRemoteParticipantTrackChanged(
                RemoteParticipantTrackEvent(connectionId: id, participantId: name, kind: "video", isActive: isOn))
        }

        let screen = VideoCallViewController(session: session)
        screen.loadViewIfNeeded()
        screen.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        screen.viewDidAppear(false)
        await session.callState.transition(to: .connected(.outbound(.video), call))

        try await camera(of: "bob", isOn: true)
        try await wait("ready while the app is on the screen") { screen.pipController != nil }
        let first = screen.pipController
        try await camera(of: "bob", isOn: false)
        try await wait("nobody to show") { screen.pipController == nil }
        try await camera(of: "bob", isOn: true)
        try await wait("ready for who came back") { screen.pipController != nil }
        #expect(screen.pipController !== first)
        await session.callState.transition(to: .ended(.userInitiated, call))
    }
}
#endif
