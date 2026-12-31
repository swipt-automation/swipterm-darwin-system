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
            url: "https://github.com/swipt-automation/swipterm-darwin-system/releases/download/binary.6b449734a8b2/LibSwiptermDarwinSystem.xcframework.zip",
            checksum: "4a4bc0f62f30f99762fe4b6f03798f3f6093f1ed16fae99147937187b813845c"
        ),
        .target(
            name: "SwiptermDarwinSystem",
            dependencies: ["LibSwiptermDarwinSystem"],
            path: "swift"
        ),
    ]
)
