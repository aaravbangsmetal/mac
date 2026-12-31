// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let repositoryRoot = packageDirectory.deletingLastPathComponent().deletingLastPathComponent()
let coreLibraryDirectory = ProcessInfo.processInfo.environment["MAC_CORE_LIB_DIR"]
    ?? repositoryRoot.appendingPathComponent("engine/zig-out/lib").path

let package = Package(
    name: "Mac",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "MacKit", targets: ["MacKit"]),
        .executable(name: "MacApp", targets: ["MacApp"]),
        .executable(name: "mac-app-test", targets: ["MacAppTest"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.1"),
    ],
    targets: [
        .target(
            name: "CMacCore",
            path: "Sources/CMacCore",
            publicHeadersPath: "include",
            linkerSettings: [
                .unsafeFlags(["-L", coreLibraryDirectory]),
                .linkedLibrary("maccore"),
            ]
        ),
        .target(
            name: "MacKit",
            dependencies: [
                "CMacCore",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/MacKit"
        ),
        .executableTarget(
            name: "MacApp",
            dependencies: ["MacKit"],
            path: "Sources/MacApp",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        .executableTarget(
            name: "MacAppTest",
            dependencies: ["MacKit"],
            path: "Sources/MacAppTest"
        ),
    ],
    swiftLanguageModes: [.v6]
)
