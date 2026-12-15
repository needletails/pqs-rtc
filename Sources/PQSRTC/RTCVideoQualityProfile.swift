//
//  RTCVideoQualityProfile.swift
//  pqs-rtc
//
//  SFU/group-call video quality presets.
//

import Foundation

/// Video quality profile used to tune SFU/group-call sender behavior.
///
/// Notes:
/// - These are **sender-side ceilings**; SwiftRTC's congestion control adapts below them, the
///   size of the pictures included.
/// - `swift-sfu` does not transcode; selecting a higher profile allows higher quality on good uplink.
public enum RTCVideoQualityProfile: Sendable, Equatable {
    /// Lowest data use; favors continuity over detail on weak networks.
    case low
    /// Balanced defaults suitable for most networks (good quality, robust on poor uplink).
    case standard
    /// Higher ceiling for consistently strong uplinks (e.g. Wi‑Fi).
    case high
    /// Highest practical ceiling (best quality on great uplink; may stress weak uplinks more).
    case highest
}

extension RTCVideoQualityProfile {
    struct AdaptiveConfig: Sendable {
        /// Maximum bitrate cap applied (allows high quality on strong uplink).
        let maxBitrateBps: Int
        /// The bandwidth estimate from which on `highFps` is used.
        let highFpsThresholdBps: Int
        let lowFps: Int
        let highFps: Int
    }

    /// Base adaptive config for the selected profile (multi-party SFU / group defaults).
    var adaptiveConfig: AdaptiveConfig {
        switch self {
        case .low:
#if os(iOS)
            return AdaptiveConfig(
                maxBitrateBps: 850_000,
                highFpsThresholdBps: 600_000,
                lowFps: 7,
                highFps: 12
            )
#else
            return AdaptiveConfig(
                maxBitrateBps: 1_000_000,
                highFpsThresholdBps: 700_000,
                lowFps: 7,
                highFps: 15
            )
#endif
        case .standard:
#if os(iOS)
            return AdaptiveConfig(
                maxBitrateBps: 1_500_000,
                highFpsThresholdBps: 450_000,
                lowFps: 15,
                highFps: 24
            )
#else
            return AdaptiveConfig(
                maxBitrateBps: 4_000_000,
                highFpsThresholdBps: 600_000,
                lowFps: 15,
                highFps: 30
            )
#endif
        case .high:
#if os(iOS)
            return AdaptiveConfig(
                maxBitrateBps: 2_200_000,
                highFpsThresholdBps: 600_000,
                lowFps: 18,
                highFps: 24
            )
#else
            return AdaptiveConfig(
                maxBitrateBps: 6_000_000,
                highFpsThresholdBps: 1_200_000,
                lowFps: 15,
                highFps: 30
            )
#endif
        case .highest:
#if os(iOS)
            return AdaptiveConfig(
                maxBitrateBps: 3_000_000,
                highFpsThresholdBps: 800_000,
                lowFps: 20,
                highFps: 30
            )
#else
            return AdaptiveConfig(
                maxBitrateBps: 8_000_000,
                highFpsThresholdBps: 1_800_000,
                lowFps: 15,
                highFps: 30
            )
#endif
        }
    }

    /// Adaptive config for an SFU room, optionally elevated for ephemeral 2-person calls.
    func sfuAdaptiveConfig(oneToOneSfu: Bool) -> AdaptiveConfig {
        guard oneToOneSfu else { return adaptiveConfig }
        return adaptiveConfig.elevatedForOneToOneSfu()
    }
}

extension RTCVideoQualityProfile.AdaptiveConfig {
    /// Elevated ceilings for ephemeral 2-person SFU calls (camera 1:1 routed through the SFU).
    fileprivate func elevatedForOneToOneSfu() -> Self {
#if os(iOS)
        return Self(
            maxBitrateBps: max(maxBitrateBps, 2_200_000),
            highFpsThresholdBps: min(highFpsThresholdBps, 400_000),
            lowFps: max(lowFps, 20),
            highFps: max(highFps, 24)
        )
#elseif os(Android)
        return Self(
            maxBitrateBps: max(maxBitrateBps, 4_000_000),
            highFpsThresholdBps: min(highFpsThresholdBps, 500_000),
            lowFps: max(lowFps, 18),
            highFps: max(highFps, 30)
        )
#else
        return Self(
            maxBitrateBps: max(maxBitrateBps, 5_000_000),
            highFpsThresholdBps: min(highFpsThresholdBps, 600_000),
            lowFps: max(lowFps, 20),
            highFps: max(highFps, 30)
        )
#endif
    }
}

#if os(iOS)
extension RTCVideoQualityProfile.AdaptiveConfig {
    func adjustedForThermalState(_ state: ProcessInfo.ThermalState) -> Self {
        switch state {
        case .nominal:
            return self
        case .fair:
            return capped(
                maxBitrateBps: 1_100_000,
                lowFps: min(lowFps, 12),
                highFps: min(highFps, 18)
            )
        case .serious:
            return capped(
                maxBitrateBps: 750_000,
                lowFps: min(lowFps, 10),
                highFps: min(highFps, 15)
            )
        case .critical:
            return capped(
                maxBitrateBps: 450_000,
                lowFps: min(lowFps, 8),
                highFps: min(highFps, 12)
            )
        @unknown default:
            return capped(
                maxBitrateBps: 750_000,
                lowFps: min(lowFps, 10),
                highFps: min(highFps, 15)
            )
        }
    }

    private func capped(
        maxBitrateBps capMaxBitrateBps: Int,
        lowFps capLowFps: Int,
        highFps capHighFps: Int
    ) -> Self {
        let nextMax = min(maxBitrateBps, capMaxBitrateBps)
        let nextLowFps = max(1, capLowFps)
        let nextHighFps = max(nextLowFps, capHighFps)
        return Self(
            maxBitrateBps: nextMax,
            highFpsThresholdBps: min(highFpsThresholdBps, nextMax),
            lowFps: nextLowFps,
            highFps: nextHighFps
        )
    }
}
#endif
