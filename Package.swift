// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "GoodDisplay",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .target(
            name: "DDCCore",
            path: "Sources/DDCCore",
            linkerSettings: [
                .linkedFramework("IOKit")
            ]
        ),
        .executableTarget(
            name: "GoodDisplayDDC",
            dependencies: ["DDCCore"],
            path: "Sources/GoodDisplayDDC"
        ),
        .executableTarget(
            name: "GoodDisplay",
            dependencies: ["DDCCore"],
            path: "Sources/GoodDisplay",
            linkerSettings: [
                // Swift 6.4's default SwiftBuild backend stamps sdk=14.0
                // (matching minos) instead of the active macOS SDK, which
                // disables Liquid Glass styling on macOS 26+.
                .unsafeFlags([
                    "-Xlinker", "-platform_version",
                    "-Xlinker", "macos",
                    "-Xlinker", "14.0",
                    "-Xlinker", "27.0"
                ]),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("SwiftUI")
            ]
        )
    ]
)
