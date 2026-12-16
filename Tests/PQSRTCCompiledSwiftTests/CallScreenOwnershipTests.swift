#if os(iOS) || os(macOS)
import SwiftUI
import Testing
@testable import PQSRTC

@MainActor
struct CallScreenOwnershipTests {
    /// Signing out lets go of the session while a call's screen may still be closing, and the
    /// screen's next question to it ended the app.
    @Test("a call's screen keeps its session for as long as it is there")
    func keepsSession() async throws {
        var session: RTCSession? = await RTCSession(iceServers: [], username: "u", password: "p", delegate: nil)
        weak var kept = session
        var screen: VideoCallViewController? = VideoCallViewController(session: try #require(session))
        _ = screen?.view
        session = nil
        try await Task.sleep(for: .milliseconds(300))
        #expect(kept != nil)

        // Neither holds the other for ever, also when the screen goes before a call has begun.
        withExtendedLifetime(screen) {}
        screen = nil
        for _ in 0..<100 where kept != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(kept == nil)
    }

    /// What the app keeps of the call's screen, and how often the screen wrote it.
    private final class Slot {
        var delegate: (any CallActionDelegate)?
        var writes = 0
    }

    /// SwiftUI forbids changing state while it updates a view. The call's screen did so at every
    /// update, which asked for the next one.
    @Test("the call's view tells who takes its actions once, and not during an update")
    func tellsDelegateOnce() async throws {
        let session = await RTCSession(iceServers: [], username: "u", password: "p", delegate: nil)
        let slot = Slot()
        let bridge = VideoCallActionBridge()
        func view(_ name: String) -> VideoCallViewControllerRepresentable {
            VideoCallViewControllerRepresentable(
                session: session, actionBridge: bridge,
                delegate: Binding(get: { slot.delegate }, set: { slot.delegate = $0; slot.writes += 1 }),
                errorMessage: .constant(""), endedCall: .constant(false), width: .constant(0), height: .constant(0),
                callState: .constant(.waiting), isVideoMuted: .constant(false), isAudioMuted: .constant(false),
                remotePartyNameOverride: name)
        }
#if os(macOS)
        let host = NSHostingView(rootView: view("bob"))
        func update() { host.frame.size = CGSize(width: 320, height: 480); host.layoutSubtreeIfNeeded() }
#else
        // iOS makes the view only once it is in a window.
        let host = UIHostingController(rootView: view("bob"))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func update() { host.view.setNeedsLayout(); host.view.layoutIfNeeded() }
#endif
        update()
        try #require(bridge.viewController != nil, "the view was not made")
        #expect(slot.writes == 0)
        for name in ["bob", "bobby", "robert"] {
            host.rootView = view(name)
            update()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(bridge.viewController?.remotePartyNameOverride == "robert")
        #expect(slot.delegate === bridge)
        #expect(slot.writes == 1)
    }
}
#endif
