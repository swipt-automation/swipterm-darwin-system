// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "SwiptermDarwinSystem",
    platforms: [.iOS(.v15), .macOS(.v14)],
    products: [
        .library(name: "SwiptermDarwinSystem", targets: ["SwiptermDarwinSystem"]),
    ],
    targets: [
        .target(name: "SwiptermDarwinSystem", resources: [.copy("darwin-system")]),
    ]
)
