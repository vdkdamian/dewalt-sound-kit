// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "dewalt-radio-kit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "DeWaltRadioKit", targets: ["DeWaltRadioKit"]),
    ],
    targets: [
        .target(name: "DeWaltRadioKit"),
        .testTarget(
            name: "DeWaltRadioKitTests",
            dependencies: ["DeWaltRadioKit"]
        ),
    ]
)
