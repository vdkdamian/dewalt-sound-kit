// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "dewalt-sound-kit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "DeWaltSoundKit", targets: ["DeWaltSoundKit"]),
    ],
    targets: [
        .target(name: "DeWaltSoundKit"),
        .testTarget(
            name: "DeWaltSoundKitTests",
            dependencies: ["DeWaltSoundKit"]
        ),
    ]
)
