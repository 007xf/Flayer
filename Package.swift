// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Flayer",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "Flayer", targets: ["Flayer"])
    ],
    targets: [
        .target(
            name: "CFlayerMPV",
            path: "Sources/CFlayerMPV",
            publicHeadersPath: "include",
            cSettings: [.define("GL_SILENCE_DEPRECATION")],
            linkerSettings: [.linkedFramework("OpenGL")]
        ),
        .target(name: "CVodPublicHTTP", path: "Sources/CVodPublicHTTP",
                publicHeadersPath: "include", linkerSettings: [.linkedLibrary("curl")]),
        .executableTarget(
            name: "Flayer",
            dependencies: ["CFlayerMPV", "CVodPublicHTTP"],
            path: "Sources/Flayer",
            exclude: ["UISwiftUI"],
            resources: [.copy("Resources")]
        ),
        .testTarget(
            name: "FlayerTests",
            dependencies: ["Flayer"],
            path: "Tests/FlayerTests"
        )
    ]
)
