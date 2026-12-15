//
//  NeedleTailLogHandler.swift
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
import Logging
import NeedleTailLogger

/// Writes what SwiftRTC logs through `NeedleTailLogger`, so that its lines look like the rest.
struct NeedleTailLogHandler: LogHandler {
    var logLevel: Logging.Logger.Level = .info
    var metadata: Logging.Logger.Metadata = [:]
    private let write: @Sendable (Logging.Logger.Level, String) -> Void

    init(label: String) {
        let logger = NeedleTailLogger(label)
        self.init { level, line in
            logger.log(level: .init(rawValue: level.rawValue) ?? .info, message: "\(line)")
        }
    }

    init(write: @escaping @Sendable (Logging.Logger.Level, String) -> Void) {
        self.write = write
    }

    subscript(metadataKey name: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[name] }
        set { metadata[name] = newValue }
    }

    /// One line, as `[ice] state changed connection=470fad88 state=connected`.
    func log(event: LogEvent) {
        var details = metadata.merging(event.metadata ?? [:]) { $1 }
        let component = details.removeValue(forKey: "swiftrtc.component").map { "[\($0)] " } ?? ""
        let text = details
            .map { name, value in " \(name.replacingOccurrences(of: "swiftrtc.", with: ""))=\(value)" }
            .sorted()
            .joined()
        write(event.level, "\(component)\(event.message)\(text)")
    }
}
