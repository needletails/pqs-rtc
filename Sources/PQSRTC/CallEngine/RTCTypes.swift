//
//  RTCTypes.swift
//  pqs-rtc
//
//  Copyright (c) 2026 NeedleTails Organization.
//
//  This project is licensed under the MIT License.
//
//  See the LICENSE file for more information.
//
//
//  This file is part of the PQSRTC SDK, which provides
//  Frame Encrypted VoIP Capabilities
//

import Foundation

// The call engine's types on every platform. `RTCSession` is written against these names;
// SwiftRTC does the work behind them.

enum RTCSdpType: Int, Sendable {
    case offer, prAnswer, answer, rollback
}

enum RTCSignalingState: String, Sendable, CustomStringConvertible {
    case stable, haveLocalOffer, haveLocalPrAnswer, haveRemoteOffer, haveRemotePrAnswer, closed
    var description: String { rawValue }
}

enum RTCIceGatheringState: String, Sendable, CustomStringConvertible {
    case new, gathering, complete
    var description: String { rawValue }
}

enum RTCIceConnectionState: String, Sendable, CustomStringConvertible {
    case new, checking, connected, completed, failed, disconnected, closed, count
    var description: String { rawValue }
}

enum RTCPeerConnectionState: Int, Sendable {
    case new, connecting, connected, disconnected, failed, closed
}

enum RTCMediaStreamTrackState: Int, Sendable {
    case live, ended
}

enum RTCRtpMediaType: Int, Sendable {
    case audio, video
}

enum RTCRtpTransceiverDirection: Int, Sendable {
    case sendRecv, sendOnly, recvOnly, inactive, stopped

    init(sends: Bool, receives: Bool) {
        self = switch (sends, receives) {
        case (true, true): .sendRecv
        case (true, false): .sendOnly
        case (false, true): .recvOnly
        case (false, false): .inactive
        }
    }

    var sends: Bool { self == .sendRecv || self == .sendOnly }
    var receives: Bool { self == .sendRecv || self == .recvOnly }
}

let kRTCMediaStreamTrackKindAudio = "audio"
let kRTCMediaStreamTrackKindVideo = "video"
let kRTCMediaConstraintsOfferToReceiveAudio = "OfferToReceiveAudio"
let kRTCMediaConstraintsOfferToReceiveVideo = "OfferToReceiveVideo"
let kRTCMediaConstraintsIceRestart = "IceRestart"
let kRTCMediaConstraintsValueTrue = "true"
let kRTCMediaConstraintsValueFalse = "false"

final class RTCSessionDescription: NSObject, Sendable {
    let type: RTCSdpType
    let sdp: String

    init(type: RTCSdpType, sdp: String) {
        self.type = type
        self.sdp = sdp
    }
}

final class RTCIceCandidate: NSObject, Sendable {
    let sdp: String
    let sdpMLineIndex: Int32
    let sdpMid: String?

    init(sdp: String, sdpMLineIndex: Int32, sdpMid: String?) {
        self.sdp = sdp
        self.sdpMLineIndex = sdpMLineIndex
        self.sdpMid = sdpMid
    }
}

final class RTCMediaStream: NSObject, Sendable {
    let streamId: String

    init(streamId: String) { self.streamId = streamId }
}

/// What an offer asks for beyond the transceivers' own state: `OfferToReceiveAudio`,
/// `OfferToReceiveVideo` and `IceRestart`. Other names have no effect.
final class RTCMediaConstraints: Sendable {
    private let mandatory: [String: String]

    init(mandatoryConstraints: [String: String]?, optionalConstraints: [String: String]?) {
        mandatory = mandatoryConstraints ?? [:]
    }

    /// Nil when the constraint was not given.
    func flag(_ name: String) -> Bool? {
        mandatory[name].map { $0 == kRTCMediaConstraintsValueTrue }
    }
}

struct RTCIceServer: Sendable {
    let urlStrings: [String]
    let username: String
    let credential: String
}

final class RTCConfiguration {
    var iceServers: [RTCIceServer] = []
    var iceTransportPolicy = IceTransportSelection.all
    var enableDscp = false
    /// Media travels only sealed by a frame cryptor: without one nothing is sent, and
    /// nothing received is decoded.
    var requiresFrameEncryption = false
}

/// The media sections of a description, as far as the peer connection reads them itself.
struct RTCSdpSection {
    var isAudio = false, isVideo = false
    var mid = ""
    var isRejected = false
    var direction = RTCRtpTransceiverDirection.sendRecv
    var trackId: String?
    var streamIds: [String] = []
    /// Names from `a=rtpmap`, lower case, in the order of the `m=` line.
    var codecs: [String] = []

    static func sections(of sdp: String) -> [RTCSdpSection] {
        var sections: [RTCSdpSection] = []
        var session = RTCRtpTransceiverDirection.sendRecv
        var payloadTypes: [Substring] = []
        var names: [Substring: String] = [:]
        func finishCodecs() {
            guard !sections.isEmpty else { return }
            sections[sections.count - 1].codecs = payloadTypes.compactMap { names[$0] }
        }
        for line in sdp.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("m=") {
                finishCodecs()
                let fields = line.dropFirst(2).split(separator: " ")
                var section = RTCSdpSection()
                section.isAudio = fields.first == "audio"
                section.isVideo = fields.first == "video"
                section.isRejected = fields.count > 1 && fields[1] == "0"
                section.direction = session
                sections.append(section)
                payloadTypes = Array(fields.dropFirst(3))
                names = [:]
                continue
            }
            let direction: RTCRtpTransceiverDirection? = switch line {
            case "a=sendrecv": .sendRecv
            case "a=sendonly": .sendOnly
            case "a=recvonly": .recvOnly
            case "a=inactive": .inactive
            default: nil
            }
            guard let last = sections.indices.last else {
                if let direction { session = direction }
                continue
            }
            if let direction {
                sections[last].direction = direction
            } else if line.hasPrefix("a=mid:") {
                sections[last].mid = String(line.dropFirst(6))
            } else if line.hasPrefix("a=msid:") {
                // RFC 8830 section 2: "<stream> [<track>]", "-" for no stream.
                let fields = line.dropFirst(7).split(separator: " ").map(String.init)
                if let stream = fields.first, stream != "-", !sections[last].streamIds.contains(stream) {
                    sections[last].streamIds.append(stream)
                }
                if fields.count > 1 { sections[last].trackId = fields[1] }
            } else if line.hasPrefix("a=rtpmap:") {
                let fields = line.dropFirst(9).split(separator: " ")
                if fields.count > 1, let name = fields[1].split(separator: "/").first {
                    names[fields[0]] = name.lowercased()
                }
            }
        }
        finishCodecs()
        return sections
    }
}

enum RTCEngineError: Error, LocalizedError {
    case closed
    case wrongState(RTCSignalingState)
    case noOffer

    var errorDescription: String? {
        switch self {
        case .closed: "The peer connection is closed"
        case .wrongState(let state): "Called in the wrong signaling state: \(state)"
        case .noOffer: "No offer or answer was created for this description"
        }
    }
}
