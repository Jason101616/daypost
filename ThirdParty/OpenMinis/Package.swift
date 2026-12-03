// swift-tools-version: 6.0
import PackageDescription

// Code ported from OpenMinis (GPL-3.0). See UPSTREAM.md.
let package = Package(
    name: "OpenMinis",
    platforms: [.macOS(.v15), .iOS(.v17)],
    products: [.library(name: "OpenMinisProviders", targets: ["OpenMinisProviders"])],
    dependencies: [
        .package(url: "https://github.com/jamesrochabrun/SwiftAnthropic", exact: "2.2.0"),
    ],
    targets: [
        .target(
            name: "OpenMinisProviders",
            dependencies: [.product(name: "SwiftAnthropic", package: "SwiftAnthropic")],
            // Upstream builds in the Swift 5 language mode.
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(
            name: "OpenMinisProvidersTests",
            dependencies: ["OpenMinisProviders"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
