#if os(iOS) || os(macOS)
import Testing
@testable import PQSRTC

/// A person's tile is made when their track comes and again when signalling settles. Both can
/// run at once, and each looked for a tile before the other had added its own: the person was
/// shown twice.
@MainActor
struct OneTilePerPersonTests {
    @Test("a second tile of the same name is turned away")
    func sameName() throws {
        let tiles = VideoViews()
        func tile(_ name: String) throws -> VideoViewModel {
            VideoViewModel(videoView: try NTMTKView(type: .sample, contextName: name), participantId: "bob", connectionId: "call")
        }
        let bob = try tile("participant_bob")
        #expect(tiles.addView(bob))
        #expect(try !tiles.addView(tile("participant_bob")))
        #expect(tiles.views.map(\.id) == [bob.id])

        // His screen is another tile, in front.
        let screen = try tile("screen_bob")
        #expect(tiles.addView(screen, at: 0))
        #expect(tiles.views.map(\.id) == [screen.id, bob.id])

        // Gone, he can come back.
        tiles.removeView(bob)
        #expect(try tiles.addView(tile("participant_bob")))
    }
}
#endif
