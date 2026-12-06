// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AtelierCloud",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "AtelierCloud", targets: ["AtelierCloud"])],
    targets: [
        .target(name: "AtelierCloud"),
        .testTarget(name: "AtelierCloudTests", dependencies: ["AtelierCloud"])
    ]
)
