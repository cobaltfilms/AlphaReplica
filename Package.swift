// swift-tools-version: 5.10
import PackageDescription

// AlphaReplica — verified offload, copy certificates, picture reports, LTO, cloud.
// GPL-3.0. Zero external package dependencies, on purpose: the app must build
// from a public clone with a stock toolchain. xxHash is vendored C (BSD-2).
// Clouds and servers go through rclone (MIT), a separate program shipped inside the app
// (scripts/fetch-rclone.sh), never linked.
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
        .library(name: "ReplicaBatch", targets: ["ReplicaBatch"]),
        .library(name: "ReplicaSync", targets: ["ReplicaSync"]),
        .library(name: "ReplicaReports", targets: ["ReplicaReports"]),
        .library(name: "ReplicaTape", targets: ["ReplicaTape"]),
        .library(name: "ReplicaCockpit", targets: ["ReplicaCockpit"]),
        .library(name: "ReplicaMedia", targets: ["ReplicaMedia"]),
        .library(name: "ReplicaCloud", targets: ["ReplicaCloud"]),
        .library(name: "ReplicaUpdate", targets: ["ReplicaUpdate"]),
        .library(name: "ReplicaFeedback", targets: ["ReplicaFeedback"]),
    ],
    targets: [
        .target(name: "CXXHash", path: "Sources/CXXHash"),
        .target(name: "ReplicaHash", dependencies: ["CXXHash"]),
        .target(name: "ReplicaMHL", dependencies: ["ReplicaHash"]),
        .target(name: "ReplicaEngine", dependencies: ["ReplicaHash", "ReplicaMHL"],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "ReplicaKit", dependencies: ["ReplicaHash", "ReplicaEngine", "ReplicaMedia"]),
        // Batches of copies a script prepares in the app (docs/scripting.md): the manifest, its check
        // against the disks, and the folder where the command line and the app meet.
        .target(name: "ReplicaBatch", dependencies: ["ReplicaHash", "ReplicaMHL", "ReplicaEngine", "ReplicaKit"]),
        // Two folders completed from each other, names written differently taken into account (docs/sync.md).
        .target(name: "ReplicaSync", dependencies: ["ReplicaHash", "ReplicaMHL", "ReplicaEngine"]),
        // TEST UNIT READY through IOKit: whether a drive holds a cartridge, without loading it.
        .target(name: "CTapeProbe", path: "Sources/CTapeProbe",
                linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        .target(name: "ReplicaTape", dependencies: ["ReplicaHash", "ReplicaMHL", "ReplicaEngine", "CTapeProbe"],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        // Cockpit, Cobalt's planner (docs/bridge.md): compositions, reports, its catalogue. Optional;
        // the app shows none of it until a Cockpit address is set (Settings › Tape).
        .target(name: "ReplicaCockpit", dependencies: ["ReplicaTape", "ReplicaHash", "ReplicaBatch"]),
        .target(name: "ReplicaMedia"),
        .target(name: "ReplicaCloud", dependencies: ["ReplicaHash", "ReplicaMHL", "ReplicaEngine"]),
        // The suite's updater (AlphaShared's, reviewed 2026-12-01), until AlphaShared is public.
        .target(name: "ReplicaUpdate"),
        // Help › Report a Problem…: the suite's feedback relay files a public issue (AlphaShared's
        // FeedbackClient, rewritten: no package dependency, no token).
        .target(name: "ReplicaFeedback"),
        .target(name: "ReplicaReports", dependencies: ["ReplicaHash", "ReplicaEngine", "ReplicaMHL", "ReplicaKit", "ReplicaMedia", "ReplicaCloud"]),
        .executableTarget(name: "AlphaReplica",
                          dependencies: ["ReplicaSync", "ReplicaHash", "ReplicaMHL", "ReplicaEngine", "ReplicaKit", "ReplicaBatch", "ReplicaReports", "ReplicaTape", "ReplicaCockpit", "ReplicaMedia", "ReplicaCloud", "ReplicaUpdate", "ReplicaFeedback"],
                          path: "Sources/AlphaReplicaApp",
                          linkerSettings: [.linkedFramework("NetFS")]),
        .executableTarget(name: "replica", dependencies: ["ReplicaEngine", "ReplicaMHL", "ReplicaHash", "ReplicaKit", "ReplicaBatch", "ReplicaSync", "ReplicaReports", "ReplicaTape", "ReplicaCockpit", "ReplicaMedia", "ReplicaCloud"]),

        .testTarget(name: "ReplicaHashTests", dependencies: ["ReplicaHash"]),
        .testTarget(name: "ReplicaMHLTests", dependencies: ["ReplicaMHL", "ReplicaHash"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "ReplicaMediaTests", dependencies: ["ReplicaMedia", "ReplicaReports", "ReplicaEngine", "ReplicaKit"]),
        .testTarget(name: "ReplicaTapeTests", dependencies: ["ReplicaTape", "ReplicaCockpit", "ReplicaEngine", "ReplicaMHL", "ReplicaHash"],
                    resources: [.copy("Fixtures")]),
        .testTarget(name: "ReplicaBatchTests", dependencies: ["ReplicaBatch", "ReplicaEngine", "ReplicaHash", "ReplicaMHL"]),
        .testTarget(name: "ReplicaCockpitTests", dependencies: ["ReplicaCockpit", "ReplicaBatch", "ReplicaEngine"]),
        .testTarget(name: "ReplicaSyncTests", dependencies: ["ReplicaSync", "ReplicaEngine"]),
        .testTarget(name: "ReplicaKitTests", dependencies: ["ReplicaKit"]),
        .testTarget(name: "ReplicaReportsTests", dependencies: ["ReplicaReports", "ReplicaEngine", "ReplicaKit", "ReplicaMHL", "ReplicaMedia"]),
        .testTarget(name: "ReplicaEngineTests", dependencies: ["ReplicaEngine", "ReplicaMHL", "ReplicaHash"]),
        .testTarget(name: "ReplicaCloudTests", dependencies: ["ReplicaCloud", "ReplicaEngine", "ReplicaMHL", "ReplicaHash"]),
        .testTarget(name: "ReplicaFeedbackTests", dependencies: ["ReplicaFeedback"]),
        .testTarget(name: "ReplicaUpdateTests", dependencies: ["ReplicaUpdate"],
                    resources: [.copy("Fixtures")]),
    ]
)
