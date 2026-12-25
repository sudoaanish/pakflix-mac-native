// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PAKFLIX",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "PAKFLIX", targets: ["PAKFLIX"])],
    targets: [
        .target(
            name: "NativePlayer",
            path: "Sources/NativePlayer",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(["-I/opt/homebrew/include", "-I/usr/local/include"])],
            linkerSettings: [
                .unsafeFlags(["-L/opt/homebrew/lib", "-L/usr/local/lib"]),
                .linkedLibrary("mpv"),
                .linkedFramework("AppKit"),
                .linkedFramework("OpenGL")
            ]
        ),
        .executableTarget(
            name: "PAKFLIX",
            dependencies: ["NativePlayer"],
            path: "Sources/PAKFLIX",
            resources: [.process("Resources")],
            swiftSettings: [.define("PAKFLIX_SECURE_MEDIA_GATEWAY")]
        ),
        .testTarget(
            name: "PAKFLIXTests",
            dependencies: ["PAKFLIX"],
            path: "Tests/PAKFLIXTests",
            swiftSettings: [.define("PAKFLIX_SECURE_MEDIA_GATEWAY")]
        )
    ]
)
