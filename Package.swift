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
            url: "https://github.com/swipt-automation/swipterm-darwin-system/releases/download/binary.6d9c31522b59/LibSwiptermDarwinSystem.xcframework.zip",
            checksum: "434cfb05069333e88f36b6c34ef2117b014edacba69251dd2cc16da19dedb5a7"
        ),
        .target(
            name: "SwiptermDarwinSystem",
            dependencies: ["LibSwiptermDarwinSystem"],
            path: "swift"
        ),
    ]
)
