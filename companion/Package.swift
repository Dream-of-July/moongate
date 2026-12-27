// swift-tools-version: 5.10
import PackageDescription

// The iPhone companion: the wire format both ends share, the iroh transport,
// and a development host that serves a folder. The Moongate app links it
// through the root Package.swift for its iPhone host.
let package = Package(
    name: "MoongateCompanion",
    platforms: [.macOS("14.5"), .iOS("26.0")],
    products: [
        .library(name: "MoongateStream", targets: ["MoongateStream"]),
        .library(name: "MoongateSubtitleTranslation", targets: ["MoongateSubtitleTranslation"]),
        .library(name: "MoongateRemoteCore", targets: ["MoongateRemoteCore"]),
        .library(name: "MoongateRemoteKit", targets: ["MoongateRemoteKit"]),
        .executable(name: "moongate-remote-host", targets: ["moongate-remote-host"]),
    ],
    dependencies: [
        .package(url: "https://github.com/n0-computer/iroh-ffi", exact: "1.2.0"),
    ],
    targets: [
        .target(name: "MoongateStream", dependencies: ["MoongateSubtitleTranslation", "MoongateRemoteCore"]),
        .testTarget(name: "MoongateStreamTests", dependencies: ["MoongateStream", "MoongateRemoteCore"]),
        .target(name: "MoongateSubtitleTranslation"),
        .testTarget(name: "MoongateSubtitleTranslationTests", dependencies: ["MoongateSubtitleTranslation"]),
        // Foundation only: messages, framing, pairing, playback and resume
        // rules, and the request handler. Everything here is unit-tested
        // without a network.
        .target(name: "MoongateRemoteCore"),
        // Moves bytes over iroh. Knows nothing about libraries or players.
        .target(
            name: "MoongateRemoteKit",
            dependencies: ["MoongateRemoteCore", .product(name: "IrohLib", package: "iroh-ffi")]
        ),
        // Development host: a folder of Moongate outputs as a library.
        .target(name: "MoongateRemoteDevHost", dependencies: ["MoongateRemoteCore"]),
        .executableTarget(
            name: "moongate-remote-host",
            dependencies: ["MoongateRemoteKit", "MoongateRemoteDevHost"]
        ),
        .testTarget(name: "MoongateRemoteCoreTests", dependencies: ["MoongateRemoteCore"]),
        .testTarget(name: "MoongateRemoteDevHostTests", dependencies: ["MoongateRemoteDevHost"]),
        .testTarget(name: "MoongateRemoteKitTests", dependencies: [
            "MoongateRemoteKit", "MoongateRemoteDevHost", .product(name: "IrohLib", package: "iroh-ffi")
        ]),
    ]
)
