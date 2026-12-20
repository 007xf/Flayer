// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Flayer",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "Flayer", targets: ["Flayer"]),
        .library(name: "FlayerDomainRules", targets: ["FlayerDomainRules"])
    ],
    targets: [
        .target(
            name: "FlayerDomainRules",
            path: "Sources/FlayerDomainRules"
        ),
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
            dependencies: ["FlayerDomainRules", "CFlayerMPV", "CVodPublicHTTP"],
            path: "Sources/Flayer",
            resources: [.copy("Resources")]
        ),
        .testTarget(
            name: "FlayerDomainRulesTests",
            dependencies: ["FlayerDomainRules"],
            path: "Tests/FlayerDomainRulesTests"
        ),
        .testTarget(
            name: "FlayerTests",
            dependencies: ["Flayer"],
            path: "Tests/FlayerTests"
        )
    ]
)
