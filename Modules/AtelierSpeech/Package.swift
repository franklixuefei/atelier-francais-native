// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AtelierSpeech",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "AtelierSpeech", targets: ["AtelierSpeech"])],
    targets: [
        .target(name: "AtelierSpeech", resources: [.copy("Resources/Recordings")]),
        .testTarget(name: "AtelierSpeechTests", dependencies: ["AtelierSpeech"]),
    ]
)
