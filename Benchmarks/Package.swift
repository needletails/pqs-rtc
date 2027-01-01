// swift-tools-version: 6.4

import PackageDescription

// A package of its own, so that nothing that uses PQSRTC ever downloads the benchmark tool.
// Benchmarks/README.md says how to run it.
let package = Package(
    name: "Benchmarks",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(name: "pqs-rtc", path: ".."),
        .package(url: "https://github.com/ordo-one/benchmark.git", from: "1.47.0"),
        .package(url: "https://github.com/needletails/swift-rtc.git", from: "1.2.1"),
    ],
    targets: [
        .executableTarget(
            name: "CallBenchmarks",
            dependencies: [
                .product(name: "PQSRTC", package: "pqs-rtc"),
                .product(name: "SwiftRTC", package: "swift-rtc"),
                .product(name: "Benchmark", package: "benchmark"),
            ],
            path: "Benchmarks/CallBenchmarks",
            plugins: [.plugin(name: "BenchmarkPlugin", package: "benchmark")]
        ),
    ]
)
