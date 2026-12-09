// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LocalJournal",
    platforms: [
        .macOS(.v15),
        .iOS(.v17),
    ],
    products: [
        .library(name: "LocalJournalCore", targets: ["LocalJournalCore"]),
        .library(
            name: "LocalJournalCloudKit",
            targets: ["LocalJournalCloudKit"]
        ),
        .executable(name: "LocalJournalApp", targets: ["LocalJournalApp"]),
        .executable(name: "LocalJournalCoreChecks", targets: ["LocalJournalCoreChecks"]),
        .executable(name: "LocalJournalSmoke", targets: ["LocalJournalSmoke"]),
    ],
    dependencies: [
        // Ported from OpenMinis (GPL-3.0). See ThirdParty/OpenMinis/UPSTREAM.md.
        .package(path: "ThirdParty/OpenMinis"),
    ],
    targets: [
        .target(
            name: "LocalJournalSQLiteIdentityGuard",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .target(
            name: "LocalJournalCore",
            dependencies: [.product(name: "OpenMinisProviders", package: "OpenMinis")],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .target(
            name: "LocalJournalCoreInternalSupport",
            dependencies: [
                "LocalJournalCore",
                "LocalJournalSQLiteIdentityGuard",
            ]
        ),
        .target(
            name: "LocalJournalUITestFixtureSupport"
        ),
        .target(
            name: "LocalJournalCloudKit",
            dependencies: ["LocalJournalCore"]
        ),
        .target(
            name: "LocalJournalCloudKitInternalSupport",
            dependencies: ["LocalJournalCloudKit", "LocalJournalCore"]
        ),
        .executableTarget(
            name: "LocalJournalApp",
            dependencies: ["LocalJournalCore"],
            exclude: ["Assets.xcassets", "Fonts"]
        ),
        .executableTarget(
            name: "LocalJournalCoreChecks",
            dependencies: ["LocalJournalCore"]
        ),
        .executableTarget(
            name: "LocalJournalSmoke",
            dependencies: ["LocalJournalCore"]
        ),
        .testTarget(
            name: "LocalJournalCoreTests",
            dependencies: [
                "LocalJournalCore",
                "LocalJournalCoreInternalSupport",
                "LocalJournalUITestFixtureSupport",
            ]
        ),
        .testTarget(
            name: "LocalJournalCloudKitTests",
            dependencies: [
                "LocalJournalCloudKit",
                "LocalJournalCloudKitInternalSupport",
            ]
        ),
    ]
)
