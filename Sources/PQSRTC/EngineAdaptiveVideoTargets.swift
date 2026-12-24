//
//  EngineAdaptiveVideoTargets.swift
//  pqs-rtc
//
//  Pure helpers for SFU adaptive video sender targets (Apple + Android).
//

import Foundation

/// The most a camera may send.
///
/// SwiftRTC keeps the encoder within the bandwidth it measures and picks the size of the
/// pictures for it. These limits only hold it back further: for the quality profile, for a
/// hot phone, or while signalling needs the path.
struct AdaptiveVideoTargets: Sendable, Equatable {
    let maxBitrateBps: Int
    let maxFramerate: Int
}

enum EngineAdaptiveVideoTargets {
    /// What `cfg` allows at a bandwidth estimate, or before there is one. On a narrow path
    /// fewer pictures a second leave more bits for each.
    static func compute(
        cfg: VideoQualityProfile.AdaptiveConfig,
        availableOutgoingBps: Double?
    ) -> AdaptiveVideoTargets {
        let isWide = (availableOutgoingBps ?? 0) >= Double(cfg.highFpsThresholdBps)
        return AdaptiveVideoTargets(maxBitrateBps: cfg.maxBitrateBps, maxFramerate: isWide ? cfg.highFps : cfg.lowFps)
    }

    /// While an offer, an answer or a key message goes out: it shares the path with the video.
    static let whileSignalling = AdaptiveVideoTargets(maxBitrateBps: 120_000, maxFramerate: 7)
}

extension RTCSession {
    /// Profile-derived adaptive config for an SFU call (1:1 overlay applied when applicable).
    func sfuAdaptiveConfig(for call: Call) -> VideoQualityProfile.AdaptiveConfig {
        sfuVideoQualityProfile.sfuAdaptiveConfig(
            oneToOneSfu: Self.isTrueOneToOneSfuRoom(call: call)
        )
    }

    /// What `connection`'s camera may send now.
    func cameraTargets(for connection: RTCConnection, availableOutgoingBps: Double? = nil) -> AdaptiveVideoTargets {
        var cfg = sfuAdaptiveConfig(for: connection.call)
#if os(iOS)
        cfg = thermalAdjustedAdaptiveVideoConfig(cfg, connectionId: connection.id.normalizedConnectionId)
#endif
        let yields = SfuSignalingUplinkYieldPolicy.shouldYield(
            isGroupOrConference: !Self.isTrueOneToOneSfuRoom(call: connection.call),
            essentialInFlightCount: essentialOutboundInFlightCount(for: connection.id)
        )
        return yields ? EngineAdaptiveVideoTargets.whileSignalling
            : EngineAdaptiveVideoTargets.compute(cfg: cfg, availableOutgoingBps: availableOutgoingBps)
    }

    /// Sets the limits of `connection`'s camera; a shared screen keeps its own.
    func applyVideoSenderTargets(_ targets: AdaptiveVideoTargets, connection: RTCConnection) {
#if os(Android)
        rtcClient.setVideoSenderEncodings(maxBitrateBps: targets.maxBitrateBps, maxFramerate: targets.maxFramerate)
#else
        for sender in cameraVideoSenders(of: connection) {
            let params = sender.parameters
            for encoding in params.encodings {
                encoding.maxBitrateBps = NSNumber(value: targets.maxBitrateBps)
                encoding.maxFramerate = NSNumber(value: targets.maxFramerate)
            }
            sender.parameters = params
        }
#endif
        let id = connection.id.normalizedConnectionId
        guard adaptiveVideoLastAppliedByConnectionId[id] != targets else { return }
        adaptiveVideoLastAppliedByConnectionId[id] = targets
        logger.log(
            level: .info,
            message: "Camera limits for connectionId=\(id): maxBitrateBps=\(targets.maxBitrateBps) maxFramerate=\(targets.maxFramerate)"
        )
    }
}
