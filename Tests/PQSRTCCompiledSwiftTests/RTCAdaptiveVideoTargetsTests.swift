import Foundation
import Testing
@testable import PQSRTC

@Suite("RTCAdaptiveVideoTargets")
struct RTCAdaptiveVideoTargetsTests {
    static let profiles = [RTCVideoQualityProfile.low, .standard, .high, .highest].flatMap {
        [$0.adaptiveConfig, $0.sfuAdaptiveConfig(oneToOneSfu: true)]
    }

    /// SwiftRTC already keeps to a share of what it measures. A second cut of the same
    /// estimate here took the rest of a slow path from the picture.
    @Test("The bitrate limit is the profile's, whatever the estimate", arguments: profiles)
    func theBitrateIsLeftToTheEstimate(cfg: RTCVideoQualityProfile.AdaptiveConfig) {
        for estimate in [nil, 60_000, 250_000, 5_000_000] as [Double?] {
            #expect(RTCAdaptiveVideoTargets.compute(cfg: cfg, availableOutgoingBps: estimate).maxBitrateBps == cfg.maxBitrateBps)
        }
    }

    @Test("A narrow path gets fewer pictures a second", arguments: profiles)
    func picturesASecond(cfg: RTCVideoQualityProfile.AdaptiveConfig) {
        func rate(_ estimate: Double?) -> Int { RTCAdaptiveVideoTargets.compute(cfg: cfg, availableOutgoingBps: estimate).maxFramerate }
        let threshold = Double(cfg.highFpsThresholdBps)
        #expect(rate(nil) == cfg.lowFps)
        #expect(rate(threshold - 1) == cfg.lowFps)
        #expect(rate(threshold) == cfg.highFps)
    }

    @Test("1:1 overlay elevates iOS standard fps floor")
    func oneToOneOverlay() {
        let cfg = RTCVideoQualityProfile.standard.sfuAdaptiveConfig(oneToOneSfu: true)
#if os(iOS)
        #expect(cfg.lowFps >= 20)
        #expect(cfg.highFps >= 24)
        #expect(cfg.highFpsThresholdBps <= 400_000)
#else
        #expect(cfg.lowFps >= 18)
        #expect(cfg.highFps >= 30)
#endif
    }
}
