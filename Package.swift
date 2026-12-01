// swift-tools-version: 5.10
import PackageDescription

// AlphaReplica — verified offload, copy certificates, picture reports, LTO.
// GPL-3.0. Zero external package dependencies, on purpose: the app must build
// from a public clone with a stock toolchain. xxHash is vendored C (BSD-2).
let package = Package(
    name: "AlphaReplica",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AlphaReplica", targets: ["AlphaReplica"]),
        .executable(name: "replica", targets: ["replica"]),
        .library(name: "ReplicaHash", targets: ["ReplicaHash"]),
        .library(name: "ReplicaMHL", targets: ["ReplicaMHL"]),
        .library(name: "ReplicaEngine", targets: ["ReplicaEngine"]),
        .library(name: "ReplicaKit", targets: ["ReplicaKit"]),
        .library(name: "ReplicaReports", targets: ["ReplicaReports"]),
        .library(name: "ReplicaTape", targets: ["ReplicaTape"]),
        .library(name: "ReplicaMedia", targets: ["ReplicaMedia"]),
    ],
    targets: [
        .target(name: "CXXHash", path: "Sources/CXXHash"),
        .target(name: "ReplicaHash", dependencies: ["CXXHash"]),
        .target(name: "ReplicaMHL", dependencies: ["ReplicaHash"]),
        .target(name: "ReplicaEngine", dependencies: ["ReplicaHash", "ReplicaMHL"],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "ReplicaKit", dependencies: ["ReplicaHash", "ReplicaEngine"]),
        .target(name: "ReplicaTape", dependencies: ["ReplicaHash", "ReplicaMHL", "ReplicaEngine"],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "ReplicaMedia"),
        .target(name: "ReplicaReports", dependencies: ["ReplicaHash", "ReplicaEngine", "ReplicaMHL", "ReplicaKit", "ReplicaMedia"]),
        .executableTarget(name: "AlphaReplica",
                          dependencies: ["ReplicaHash", "ReplicaMHL", "ReplicaEngine", "ReplicaKit", "ReplicaReports", "ReplicaTape", "ReplicaMedia"],
                          path: "Sources/AlphaReplicaApp",
                          linkerSettings: [.linkedFramework("NetFS")]),
        .executableTarget(name: "replica", dependencies: ["ReplicaEngine", "ReplicaMHL", "ReplicaHash", "ReplicaKit", "ReplicaReports", "ReplicaTape", "ReplicaMedia"]),

        .testTarget(name: "ReplicaHashTests", dependencies: ["ReplicaHash"]),
        .testTarget(name: "ReplicaMHLTests", dependencies: ["ReplicaMHL", "ReplicaHash"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "ReplicaMediaTests", dependencies: ["ReplicaMedia", "ReplicaReports", "ReplicaEngine", "ReplicaKit"]),
        .testTarget(name: "ReplicaTapeTests", dependencies: ["ReplicaTape", "ReplicaEngine", "ReplicaMHL", "ReplicaHash"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "ReplicaKitTests", dependencies: ["ReplicaKit"]),
        .testTarget(name: "ReplicaReportsTests", dependencies: ["ReplicaReports", "ReplicaEngine", "ReplicaKit", "ReplicaMHL", "ReplicaMedia"]),
        .testTarget(name: "ReplicaEngineTests", dependencies: ["ReplicaEngine", "ReplicaMHL", "ReplicaHash"]),
    ]
)
