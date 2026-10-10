// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "QuietCast",
    platforms: [
        .iOS(.v26),
        .macOS(.v26)
    ],
    products: [
        .library(name: "QuietCastCore", targets: ["QuietCastCore"])
    ],
    targets: [
        .target(
            name: "QuietCastCore",
            path: "QuietCastCore"
        ),
        .testTarget(
            name: "QuietCastTests",
            dependencies: ["QuietCastCore"],
            path: "QuietCastTests"
        )
    ]
)
