// swift-tools-version: 5.10
import PackageDescription

// Benchmarks for downloading filter lists and building the DNS blocklist (see README.md).
//
// Kept outside Packages/SieveKit and depending on it by path, so the PR workflow can copy
// this directory into a checkout of the base branch and measure both sides with the same
// harness, even when the base branch predates the benchmark.
let package = Package(
    name: "SieveBenchmarks",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "../Packages/SieveKit"),
    ],
    targets: [
        .executableTarget(
            name: "sievebench",
            dependencies: [
                .product(name: "FilterKit", package: "SieveKit"),
                .product(name: "SieveShared", package: "SieveKit"),
            ]
        ),
    ]
)
