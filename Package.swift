// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "SwiptermDarwinSystem",
    platforms: [.iOS(.v15), .macOS(.v14)],
    products: [
        .library(name: "SwiptermDarwinSystem", targets: ["SwiptermDarwinSystem"]),
    ],
    targets: [
        .binaryTarget(
            name: "LibSwiptermDarwinSystem",
            path: "Frameworks/LibSwiptermDarwinSystem.xcframework"
        ),
        .target(
            name: "SwiptermDarwinSystem",
            dependencies: ["LibSwiptermDarwinSystem"],
            path: "swift"
        ),
    ]
)
