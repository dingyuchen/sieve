// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SieveKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // Pure filtering logic: DNS blocklists and packet handling.
        .library(name: "FilterKit", targets: ["FilterKit"]),
        // App Group storage + settings shared by the app and packet tunnel.
        .library(name: "SieveShared", targets: ["SieveShared"]),
        // macOS developer tool: build and query DNS blocklists.
        .executable(name: "sievectl", targets: ["sievectl"]),
    ],
    targets: [
        .target(name: "FilterKit"),
        .target(name: "SieveShared", dependencies: ["FilterKit"]),
        .executableTarget(name: "sievectl", dependencies: ["FilterKit"]),
        .testTarget(name: "FilterKitTests", dependencies: ["FilterKit"]),
        .testTarget(name: "SieveSharedTests", dependencies: ["SieveShared"]),
    ]
)
