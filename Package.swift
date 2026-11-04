// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "GoodDisplay",
    platforms: [
        .macOS(.v13)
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
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("SwiftUI")
            ]
        )
    ]
)
