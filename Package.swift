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
    dependencies: [
        .package(url: "https://github.com/wendylabsinc/dbus.git", exact: "0.4.1"),
        .package(url: "https://github.com/apple/swift-crypto.git", "4.0.0"..<"5.0.0"),
    ],
    targets: [
        .target(
            name: "DeWaltSoundKit",
            dependencies: [
                .product(
                    name: "DBUS",
                    package: "dbus",
                    condition: .when(platforms: [.linux])
                ),
                .product(
                    name: "Crypto",
                    package: "swift-crypto",
                    condition: .when(platforms: [.linux])
                ),
            ]
        ),
        .testTarget(
            name: "DeWaltSoundKitTests",
            dependencies: ["DeWaltSoundKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
