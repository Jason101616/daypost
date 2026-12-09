// swift-tools-version: 6.0
import PackageDescription

// Code ported from OpenMinis (GPL-3.0). See UPSTREAM.md.
let package = Package(
    name: "OpenMinis",
    platforms: [.macOS(.v15), .iOS(.v17)],
    // Dynamic, so Daypost's Core static library compiles against it without
    // archiving it, and each app carries it once.
    products: [.library(name: "OpenMinisProviders", type: .dynamic, targets: ["OpenMinisProviders"])],
    dependencies: [
        .package(url: "https://github.com/jamesrochabrun/SwiftAnthropic", exact: "2.2.0"),
        // Upstream's Markdown parser (cmark-gfm); upstream asks for 0.4.0 up to next major.
        .package(url: "https://github.com/swiftlang/swift-cmark", exact: "0.9.0"),
        // Upstream's math typesetting (MIT); upstream asks for 1.7.3 up to next major.
        .package(url: "https://github.com/mgriebling/SwiftMath", exact: "1.7.3"),
    ],
    targets: [
        .target(
            name: "OpenMinisProviders",
            dependencies: [
                .product(name: "SwiftAnthropic", package: "SwiftAnthropic"),
                .product(name: "cmark-gfm", package: "swift-cmark"),
                .product(name: "cmark-gfm-extensions", package: "swift-cmark"),
                .product(name: "SwiftMath", package: "SwiftMath"),
            ],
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
