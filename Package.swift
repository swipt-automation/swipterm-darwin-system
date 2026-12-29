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
            url: "https://github.com/swipt-automation/swipterm-darwin-system/releases/download/binary.9cbb4b3ec459/LibSwiptermDarwinSystem.xcframework.zip",
            checksum: "630d88237bbf39bb85c59241c3a14078b2cc0689da097b85d5271bc39e2c490a"
        ),
        .target(
            name: "SwiptermDarwinSystem",
            dependencies: ["LibSwiptermDarwinSystem"],
            path: "swift"
        ),
    ]
)
