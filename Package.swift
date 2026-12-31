// swift-tools-version: 6.4
import PackageDescription

let warnings: [SwiftSetting] = [
    .treatAllWarnings(as: .error), .treatWarning("DeprecatedDeclaration", as: .error),
]
let safe: [SwiftSetting] = warnings + [.strictMemorySafety()]
let database: Target.Dependency = .product(name: "GRDB", package: "GRDB.swift")
let mcp: Target.Dependency = .product(name: "MCP", package: "swift-sdk")
let tests: [Target.Dependency] = ["RecalldCore", "RecalldReplay", "RecalldTestKit", "RecalldMedia", database]
// SwiftPM already provides @loader_path for development and adds
// @executable_path under sanitizers. Only add the bundled runtime location.
let runtimePaths: [LinkerSetting] = [
    .unsafeFlags([
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
    ])
]

let package = Package(
    name: "recalld",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "RecalldCore", targets: ["RecalldCore"]),
        .library(name: "RecalldEmbed", targets: ["RecalldEmbed"]),
        .library(name: "RecalldReplay", targets: ["RecalldReplay"]),
        .library(name: "RecalldTestKit", targets: ["RecalldTestKit"]),
        .library(name: "RecalldMedia", targets: ["RecalldMedia"]),
        .library(name: "RecalldCapture", targets: ["RecalldCapture"]),
        .library(name: "RecalldUI", targets: ["RecalldUI"]),
        .executable(name: "recalld-cli", targets: ["RecalldTool"]),
        .executable(name: "Recalld", targets: ["RecalldApp"]),
        .executable(name: "recalld-e2e", targets: ["RecalldE2E"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.0"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0"),
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.2.0"),
    ],
    targets: [
        .target(name: "RecalldCore", dependencies: [database], swiftSettings: safe),
        .target(
            name: "RecalldEmbed",
            swiftSettings: safe + [.unsafeFlags(["-Xcc", "-DACCELERATE_NEW_LAPACK"])]),
        .target(name: "RecalldReplay", dependencies: ["RecalldCore", database], swiftSettings: safe),
        .target(
            name: "RecalldTestKit", dependencies: ["RecalldCore", "RecalldReplay"], resources: [.copy("Fixtures")],
            swiftSettings: warnings),
        .binaryTarget(name: "onnxruntime", path: "Vendor/onnxruntime.xcframework"),
        .target(
            name: "RecalldMedia",
            dependencies: [
                "RecalldCore", database, "onnxruntime",
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
                .product(name: "SpeakerKit", package: "argmax-oss-swift"),
            ], swiftSettings: warnings + [.unsafeFlags(["-Xcc", "-DACCELERATE_NEW_LAPACK"])],
            linkerSettings: runtimePaths),
        .target(
            name: "RecalldCapture", dependencies: ["RecalldCore", "RecalldEmbed", "RecalldMedia", database],
            swiftSettings: warnings),
        .target(
            name: "RecalldUI",
            dependencies: ["RecalldCore", "RecalldEmbed", "RecalldMedia", "RecalldCapture", "RecalldReplay", database],
            swiftSettings: warnings),
        .executableTarget(
            name: "RecalldApp",
            dependencies: [
                "RecalldCore", "RecalldMedia", "RecalldCapture", "RecalldUI", "RecalldReplay", "RecalldTestKit",
            ],
            swiftSettings: warnings),
        .executableTarget(
            name: "RecalldTool", dependencies: ["RecalldCore", "RecalldEmbed", "RecalldMedia", mcp],
            swiftSettings: safe),
        // Drives the bundled app from outside, as a user would. It links none of the app's own
        // modules, so what it expects is never taken from the code it checks.
        .executableTarget(name: "RecalldE2E", swiftSettings: warnings),
        // The rules that decide pass, skip and fail. They run without a screen or a permission.
        .testTarget(name: "RecalldE2ETests", dependencies: ["RecalldE2E"], swiftSettings: warnings),
        .testTarget(name: "RecalldEmbedTests", dependencies: ["RecalldEmbed"], swiftSettings: warnings),
        .testTarget(name: "RecalldCoreTests", dependencies: tests, swiftSettings: warnings),
        .testTarget(
            name: "RecalldSearchTests", dependencies: tests + ["RecalldCapture", "RecalldEmbed"],
            swiftSettings: warnings),
        .testTarget(name: "RecalldReplayTests", dependencies: tests, swiftSettings: warnings),
        .testTarget(name: "RecalldMediaTests", dependencies: tests, swiftSettings: warnings),
        .testTarget(
            name: "RecalldCaptureTests", dependencies: tests + ["RecalldCapture", "RecalldEmbed"],
            swiftSettings: warnings),
        // Links RecalldMedia through `tests`, which carries the onnxruntime rpaths exactly once.
        .testTarget(
            name: "RecalldUITests", dependencies: tests + ["RecalldCapture", "RecalldUI"], swiftSettings: warnings),
        .testTarget(
            name: "RecalldBenchTests", dependencies: tests + ["RecalldCapture", "RecalldUI", "RecalldTool", mcp],
            resources: [.copy("hevc-seek.fixture")], swiftSettings: warnings),
        .testTarget(
            name: "RecalldMCPContractTests", dependencies: tests + ["RecalldTool", "RecalldApp", mcp],
            swiftSettings: warnings),
        .testTarget(
            name: "RecalldBlackBoxE2ETests", dependencies: tests + ["RecalldCapture", "RecalldUI"],
            swiftSettings: warnings),
    ]
)
