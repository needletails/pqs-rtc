import Foundation
import Testing

/// A package that names a sibling folder cannot be resolved by URL: every consumer outside
/// this checkout layout, CI included, fails at dependency resolution.
@Suite
struct PackageManifestDependencyTests {
    @Test("the manifest names no local path dependencies but SwiftRTC")
    func manifestHasNoPathDependencies() throws {
        let manifest = try source("Package.swift")
        let active = manifest
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        // SwiftRTC has no remote yet: it is the one sibling folder, until its repository is up.
        let paths = active.components(separatedBy: "\n").filter { $0.contains(".package(path:") }
        #expect(paths.map { $0.trimmingCharacters(in: .whitespaces) } == [#".package(path: "../swift-rtc"),"#])
        #expect(!active.contains("needletail-media-kit"))
        #expect(active.contains("https://github.com/needletails/double-ratchet-kit.git"))
    }

    private func source(_ relativePath: String) throws -> String {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: packageRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }
}
