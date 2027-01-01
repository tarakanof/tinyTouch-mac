// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "TinyTouchApp",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .executableTarget(
            name: "TinyTouchApp",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/TinyTouchApp",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        .testTarget(
            name: "TinyTouchAppTests",
            dependencies: ["TinyTouchApp"],
            path: "Tests/TinyTouchAppTests"
        ),
    ]
)
