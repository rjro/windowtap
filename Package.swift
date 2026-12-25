// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WindowTap",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .library(name: "WindowTapCore", targets: ["WindowTapCore"]),
        .executable(name: "WindowTap", targets: ["WindowTapApp"]),
        .executable(name: "windowtap-cli", targets: ["WindowTapCLI"]),
    ],
    targets: [
        .target(
            name: "CAudioRingBuffer",
            path: "Sources/CAudioRingBuffer",
            publicHeadersPath: "include"
        ),
        .target(
            name: "WindowTapCore",
            dependencies: ["CAudioRingBuffer"],
            path: "Sources/WindowTapCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
            ]
        ),
        .executableTarget(
            name: "WindowTapApp",
            dependencies: ["WindowTapCore"],
            path: "Sources/WindowTapApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        .executableTarget(
            name: "WindowTapCLI",
            dependencies: ["WindowTapCore"],
            path: "Sources/WindowTapCLI"
        ),
        .testTarget(
            name: "WindowTapCoreTests",
            dependencies: ["WindowTapCore", "CAudioRingBuffer"],
            path: "Tests/WindowTapCoreTests"
        ),
    ]
)
