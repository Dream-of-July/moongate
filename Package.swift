// swift-tools-version: 5.10
import PackageDescription

// GUI（SwiftUI/AppKit/WebKit）仅 macOS；Windows 上只构建核心库与 CLI。
var packageProducts: [Product] = [
    .library(name: "MoongateMobileCore", targets: ["MoongateMobileCore"]),
    .executable(name: "moongate-cli", targets: ["moongate-cli"]),
]

var packageDependencies: [Package.Dependency] = [
    .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
]

#if os(macOS)
let subtitleTranslation: Target.Dependency = .product(name: "MoongateSubtitleTranslation", package: "companion")
#else
let subtitleTranslation: Target.Dependency = "MoongateSubtitleTranslation"
#endif

// AV1 software playback (TV4): a C shim over libdav1d, which is opened at run time
// with dlopen from Homebrew and never linked, so nothing is added to the build or
// to Package.resolved. Mac only; without the library the feature stays off.
var coreDependencies: [Target.Dependency] = ["MoongateMobileCore"]
var coreTestDependencies: [Target.Dependency] = ["MoongateCore", "MoongateMobileCore", "Moongate"]
#if os(macOS)
coreDependencies.append("CDav1dShim")
coreTestDependencies.append("CDav1dShim")
#endif

var packageTargets: [Target] = [
    // 纯契约层：不依赖桌面 Process/Homebrew/AppKit/Windows 实现，供核心逻辑复用。
    .target(name: "MoongateMobileCore", dependencies: [subtitleTranslation], path: "Sources/MoongateMobileCore"),
    // 核心逻辑：链接嗅探 + yt-dlp 封装 + 翻译 + 烧录，可被 App 和 CLI 共用
    .target(name: "MoongateCore", dependencies: coreDependencies, path: "Sources/MoongateCore"),
    // 命令行工具：跨平台（macOS / Windows），不开 GUI 也能走全流程
    .executableTarget(
        name: "moongate-cli",
        dependencies: ["MoongateCore"],
        path: "Sources/moongate-cli"
    ),
    .testTarget(
        name: "MoongateCoreTests",
        dependencies: coreTestDependencies,
        path: "Tests/MoongateCoreTests"
    ),
]

#if !os(macOS)
// Share the Foundation-only contract without the companion transport dependencies.
packageTargets.append(.target(name: "MoongateSubtitleTranslation", path: "companion/Sources/MoongateSubtitleTranslation"))
#endif

#if os(macOS)
// No build flags: SwiftPM compiles C with -Os, so the plane copies use NEON
// intrinsics rather than rely on the auto-vectoriser (see shim.c).
packageTargets.append(.target(name: "CDav1dShim", path: "Sources/CDav1dShim"))

packageProducts.append(
    .executable(name: "Moongate", targets: ["Moongate"])
)

packageTargets.append(
    // SwiftUI 图形界面 App（仅 macOS）
    .executableTarget(
        name: "Moongate",
        dependencies: [
            "MoongateCore",
            "MoongateRemoteHost",
            .product(name: "MoongateStream", package: "companion"),
            .product(name: "Sparkle", package: "Sparkle"),
        ],
        path: "Sources/Moongate"
    )
)

// The iPhone companion host. iroh (through the companion package) links only into
// this module; the app reaches it through one adapter file (Remote/AppRemoteBridge.swift).
packageDependencies.append(.package(path: "companion"))
packageTargets.append(
    .target(
        name: "MoongateRemoteHost",
        dependencies: [
            "MoongateCore",
            .product(name: "MoongateRemoteCore", package: "companion"),
            .product(name: "MoongateRemoteKit", package: "companion"),
        ],
        path: "Sources/MoongateRemoteHost"
    )
)
packageTargets.append(
    .testTarget(
        name: "MoongateRemoteHostTests",
        dependencies: [
            "MoongateRemoteHost",
            "MoongateCore",
            .product(name: "MoongateRemoteCore", package: "companion"),
        ],
        path: "Tests/MoongateRemoteHostTests"
    )
)
#endif

let package = Package(
    name: "Moongate",
    platforms: [.macOS("26.0")],
    products: packageProducts,
    dependencies: packageDependencies,
    targets: packageTargets
)
