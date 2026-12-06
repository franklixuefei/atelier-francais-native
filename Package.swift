// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "AtelierCore",
    defaultLocalization: "en",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "AtelierCore", targets: ["AtelierCore"])],
    dependencies: [.package(path: "Modules/AtelierCloud")],
    targets: [
        .target(name: "AtelierCore", dependencies: [.product(name: "AtelierCloud", package: "AtelierCloud")], path: "App",
                exclude: ["AtelierApp.swift", "StudyViews.swift", "LibraryViews.swift", "SettingsView.swift", "iOS.entitlements", "macOS.entitlements"],
                sources: ["Core/Content.swift", "Core/StudyState.swift", "Core/ReadingEngine.swift", "Core/CloudProjection.swift", "StudyStore.swift", "CourseImport.swift", "AccountController.swift"],
                resources: [.process("Core/Resources"), .process("Resources")]),
        .testTarget(name: "AtelierCoreTests", dependencies: [.target(name: "AtelierCore"), .product(name: "AtelierCloud", package: "AtelierCloud")], path: "Tests")
    ]
)
