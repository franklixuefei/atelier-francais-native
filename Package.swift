// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "AtelierCore",
    defaultLocalization: "en",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "AtelierCore", targets: ["AtelierCore"])],
    dependencies: [.package(path: "Modules/AtelierCloud"), .package(path: "Modules/AtelierSpeech")],
    targets: [
        .target(name: "AtelierCore", dependencies: [.product(name: "AtelierCloud", package: "AtelierCloud"), .product(name: "AtelierSpeech", package: "AtelierSpeech")], path: "App",
                exclude: ["AtelierApp.swift", "StudyViews.swift", "LibraryViews.swift", "SettingsView.swift", "PreviousProgressSettingsView.swift", "ReadableStudyExportButton.swift", "QuickStartView.swift", "LaunchIntroView.swift", "Assets.xcassets", "PrivacyInfo.xcprivacy", "iOS.entitlements", "macOS.entitlements"],
                sources: ["Core/Content.swift", "Core/BundledCourseCatalog.swift", "Core/StudyState.swift", "Core/ReadableStudyExport.swift", "Core/StudyReset.swift", "Core/SyncRelaunchConsent.swift", "Core/CourseRecordPayload.swift", "Core/EarlierShareEvidence.swift", "Core/EarlierShareFlow.swift", "Core/EarlierShareWorker.swift", "Core/ReadingEngine.swift", "Core/ReadingText.swift", "Core/ReadingTranslations.swift", "Core/QuickStartSample.swift", "Core/WelcomeCatReveal.swift", "CloudProjection.swift", "StudyStore.swift", "StudyResetSettingsView.swift", "EarlierShareSettingsView.swift", "CourseImport.swift", "CourseDownloads.swift", "AccountController.swift", "AppSpeechPolicy.swift", "SpeechPlaybackPreparation.swift"],
                resources: [.process("Core/Resources"), .process("Resources")]),
        .testTarget(name: "AtelierCoreTests", dependencies: [.target(name: "AtelierCore"), .product(name: "AtelierCloud", package: "AtelierCloud"), .product(name: "AtelierSpeech", package: "AtelierSpeech")], path: "Tests")
    ]
)
