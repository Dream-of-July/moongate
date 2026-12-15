// swift-tools-version:5.9
import PackageDescription

// M0 trial only: not part of the Moongate app.
let package = Package(
    name: "RemoteM0",
    platforms: [.macOS("14.5"), .iOS("17.5")],
    products: [
        .library(name: "M0Kit", targets: ["M0Kit"]),
        .executable(name: "m0-host", targets: ["m0-host"]),
    ],
    dependencies: [
        .package(url: "https://github.com/n0-computer/iroh-ffi", exact: "1.2.0"),
    ],
    targets: [
        .target(name: "M0Kit", dependencies: [.product(name: "IrohLib", package: "iroh-ffi")]),
        .executableTarget(name: "m0-host", dependencies: ["M0Kit"]),
    ]
)
