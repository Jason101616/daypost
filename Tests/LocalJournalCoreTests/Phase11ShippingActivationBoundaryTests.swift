import Foundation
import XCTest

final class Phase11ShippingActivationBoundaryTests: XCTestCase {
    func testManagedAuthorityFixtureGraphLivesOnlyInCoreInternalSupport()
        throws
    {
        let project = try text("project.yml")
        let package = try text("Package.swift")
        let supportOnlySources = [
            "JournalTaskOwnedFixtureRunAuthority.swift",
            "JournalManagedAuthorityCutover.swift",
            "JournalManagedAuthorityFinalFixedPointVerifier.swift",
            "JournalManagedAuthorityFixtureDualLease.swift",
            "JournalManagedAuthoritySQLiteRawTripletQuarantine.swift",
            "JournalManagedAuthoritySQLiteSnapshotLease.swift",
            "JournalManagedAuthoritySemanticEvidenceVerifier.swift",
            "JournalManagedAuthorityWitnessFileStore.swift",
            "JournalManagedRemoteAuthorityFence.swift",
            "JournalManagedRemoteAuthorityCutoverComposition.swift",
            "JournalManagedComposition.swift",
            "JournalMigrationManifest.swift",
            "SQLiteJournalRepository.swift",
        ]

        func count(_ needle: String, in source: String) -> Int {
            source.components(separatedBy: needle).count - 1
        }

        XCTAssertEqual(
            supportOnlySources.count,
            13,
            "fixture split contract must freeze exactly thirteen sources"
        )

        let coreSourcesRoot = repositoryRoot.appendingPathComponent(
            "Sources/LocalJournalCore",
            isDirectory: true
        )
        let supportSourcesRoot = repositoryRoot.appendingPathComponent(
            "Sources/LocalJournalCoreInternalSupport",
            isDirectory: true
        )
        func recursiveSwiftSources(at root: URL) throws -> [URL] {
            let enumerator = try XCTUnwrap(
                FileManager.default.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                )
            )
            var sources: [URL] = []
            while let url = enumerator.nextObject() as? URL {
                let values = try url.resourceValues(
                    forKeys: [.isRegularFileKey]
                )
                if values.isRegularFile == true && url.pathExtension == "swift" {
                    sources.append(url)
                }
            }
            return sources.sorted { $0.path < $1.path }
        }
        let coreSourceURLs = try recursiveSwiftSources(at: coreSourcesRoot)
        let supportSourceURLs = try recursiveSwiftSources(
            at: supportSourcesRoot
        )
        var gaps: [String] = []
        var unexpected: [String] = []
        var placementIsComplete = true
        var supportImportsAreComplete = true
        var cutoverSource = ""
        for sourceName in supportOnlySources {
            let supportURL = repositoryRoot.appendingPathComponent(
                "Sources/LocalJournalCoreInternalSupport/\(sourceName)"
            )
            let coreOwners = coreSourceURLs.filter {
                $0.lastPathComponent == sourceName
            }
            let supportOwners = supportSourceURLs.filter {
                $0.lastPathComponent == sourceName
            }
            if !coreOwners.isEmpty || supportOwners != [supportURL] {
                placementIsComplete = false
                unexpected.append(
                    "fixture source ownership is not exact: \(sourceName), "
                        + "core=\(coreOwners.map(\.path)), "
                        + "support=\(supportOwners.map(\.path))"
                )
                continue
            }
            let contents = try String(
                contentsOf: supportURL,
                encoding: .utf8
            )
            if sourceName == "JournalManagedAuthorityCutover.swift" {
                cutoverSource = contents
            }
            if !contents.contains("import LocalJournalCore") {
                supportImportsAreComplete = false
            }
        }
        if !placementIsComplete || !supportImportsAreComplete {
            gaps.append(
                "[core-internal-support-split-gap-1] all exact thirteen "
                    + "fixture sources must live only in CoreInternalSupport "
                    + "and import shipping Core through the module boundary"
            )
        }

        let seamDeclarations = [
            "enum JournalManagedLocalAuthorityMode: Int, Equatable, Sendable",
            "struct JournalManagedStoreAuthorityIdentity: Equatable, Sendable",
            "public enum JournalManagedCommandIOFault: Equatable, Sendable",
        ]
        func joinedSwiftSources(at root: URL) throws -> String {
            try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ).filter {
                $0.pathExtension == "swift"
                    && (try? $0.resourceValues(
                        forKeys: [.isRegularFileKey]
                    ).isRegularFile) == true
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
                .map { try String(contentsOf: $0, encoding: .utf8) }
                .joined(separator: "\n")
        }
        let coreSources = try joinedSwiftSources(at: coreSourcesRoot)
        let supportSources = try joinedSwiftSources(at: supportSourcesRoot)
        var seamsAreSplit = true
        for declaration in seamDeclarations {
            if count(declaration, in: coreSources) != 1
                || count(declaration, in: supportSources) != 0
            {
                seamsAreSplit = false
            }
        }
        if seamDeclarations.contains(where: { cutoverSource.contains($0) })
            || !seamsAreSplit
        {
            gaps.append(
                "[core-internal-support-split-gap-2] Cutover currently mixes "
                    + "fixture implementation with shipping-safe authority "
                    + "identity seams and must be split atomically"
            )
        }

        guard let packageCore = packageTargetBlock(
            named: "LocalJournalCore",
            in: package
        ), let packageSupport = packageTargetBlock(
            named: "LocalJournalCoreInternalSupport",
            in: package
        ) else {
            XCTFail("missing SwiftPM Core target graph")
            return
        }
        var targetGraphIsComplete = true
        if packageCore.contains("LocalJournalSQLiteIdentityGuard")
            || !packageSupport.contains("LocalJournalCore")
            || !packageSupport.contains("LocalJournalSQLiteIdentityGuard")
        {
            targetGraphIsComplete = false
        }
        for platform in ["iOS", "macOS"] {
            guard let core = projectTargetBlock(
                named: "LocalJournalCore-\(platform)",
                in: project
            ), let support = projectTargetBlock(
                named: "LocalJournalCoreInternalSupport-\(platform)",
                in: project
            ), let tests = projectTargetBlock(
                named: "LocalJournalCoreTests-\(platform)",
                in: project
            ) else {
                unexpected.append("missing \(platform) Core target graph")
                continue
            }
            if core.contains("LocalJournalSQLiteIdentityGuard")
                || !support.contains("LocalJournalCore-\(platform)")
                || !support.contains(
                    "LocalJournalSQLiteIdentityGuard-\(platform)"
                )
                || !tests.contains(
                    "LocalJournalCoreInternalSupport-\(platform)"
                )
            {
                targetGraphIsComplete = false
            }
        }
        if !targetGraphIsComplete {
            gaps.append(
                "[core-internal-support-split-gap-3] SQLite identity guard "
                    + "must move from shipping Core dependencies to the exact "
                    + "CoreInternalSupport fixture target on SwiftPM and Xcode"
            )
        }

        let productsStart = try XCTUnwrap(
            package.range(of: "products: [")?.lowerBound
        )
        let targetsStart = try XCTUnwrap(
            package.range(of: "targets: [")?.lowerBound
        )
        if package[productsStart..<targetsStart]
            .contains("LocalJournalCoreInternalSupport")
        {
            unexpected.append("CoreInternalSupport became a SwiftPM product")
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
            "LocalJournal-macOS-UITestHost",
        ] {
            guard let block = projectTargetBlock(named: product, in: project)
            else {
                unexpected.append("missing shipping product target: \(product)")
                continue
            }
            if block.contains("LocalJournalCoreInternalSupport") {
                unexpected.append(
                    "shipping product acquired CoreInternalSupport: \(product)"
                )
            }
        }

        XCTAssertEqual(
            unexpected,
            [],
            "[core-internal-support-split-unexpected] "
                + unexpected.joined(separator: "\n")
        )
        XCTAssertEqual(gaps, [], gaps.joined(separator: "\n"))
    }

    func testCloudKitDevelopmentAuditLivesOnlyInNonProductSupportTargets()
        throws
    {
        let project = try text("project.yml")
        let package = try text("Package.swift")

        for platform in ["iOS", "macOS"] {
            let support = try XCTUnwrap(
                projectTargetBlock(
                    named: "LocalJournalCloudKitInternalSupport-\(platform)",
                    in: project
                )
            )
            XCTAssertTrue(
                support.contains(
                    "- path: Sources/LocalJournalCloudKitInternalSupport"
                )
            )
            XCTAssertTrue(
                support.contains("- target: LocalJournalCloudKit-\(platform)")
            )

            let host = try XCTUnwrap(
                projectTargetBlock(
                    named: "LocalJournalCloudKitAudit-\(platform)",
                    in: project
                )
            )
            XCTAssertTrue(
                host.contains("- path: Sources/LocalJournalCloudKitAuditHost")
            )
            XCTAssertTrue(
                host.contains(
                    "- target: LocalJournalCloudKitInternalSupport-\(platform)"
                )
            )
        }

        for product in ["LocalJournal-iOS", "LocalJournal-macOS"] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("InternalSupport"))
            XCTAssertFalse(block.contains("CloudKitAuditHost"))
            XCTAssertFalse(block.contains("LOCALJOURNAL_CLOUDKIT_AUDIT"))
        }

        XCTAssertTrue(
            package.contains(
                "name: \"LocalJournalCloudKitInternalSupport\",\n"
                    + "            dependencies: [\"LocalJournalCloudKit\", \"LocalJournalCore\"]"
            )
        )
        let productsStart = try XCTUnwrap(
            package.range(of: "products: [")?.lowerBound
        )
        let targetsStart = try XCTUnwrap(
            package.range(of: "targets: [")?.lowerBound
        )
        let products = productsStart..<targetsStart
        XCTAssertFalse(
            package[products].contains("LocalJournalCloudKitInternalSupport")
        )

        for relativeRoot in [
            "Sources/LocalJournalCloudKit",
            "Sources/LocalJournalApp",
            "Sources/LocalJournalOfficial",
        ] {
            let root = repositoryRoot.appendingPathComponent(relativeRoot)
            let enumerator = try XCTUnwrap(
                FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
            )
            while let url = enumerator.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                XCTAssertFalse(
                    try String(contentsOf: url, encoding: .utf8)
                        .contains("CloudKitDevelopmentAudit"),
                    "shipping source contains Development audit: \(url.path)"
                )
            }
        }
    }

    func testCloudKitAuditSchemesCannotProfileOrArchive() throws {
        let project = try text("project.yml")
        for platform in ["iOS", "macOS"] {
            let target = "LocalJournalCloudKitAudit-\(platform)"
            XCTAssertTrue(
                project.contains(
                    "    \(target): [running, testing, analyzing]"
                ),
                "missing non-archive build types for \(target)"
            )
            let scheme = try text(
                "LocalJournal.xcodeproj/xcshareddata/xcschemes/"
                    + "\(target).xcscheme"
            )
            XCTAssertTrue(scheme.contains("buildForProfiling = \"NO\""))
            XCTAssertTrue(scheme.contains("buildForArchiving = \"NO\""))
        }
    }

    func testCloudKitDriverEscapeHatchesRequireInternalSupportSPI() throws {
        let source = try text(
            "Sources/LocalJournalCloudKit/"
                + "CloudKitSyncEngineServiceAdapter.swift"
        )
        for declaration in [
            "@_spi(CloudKitInternalSupport)\n"
                + "public enum CloudKitSyncEngineServiceMode",
            "@_spi(CloudKitInternalSupport)\n"
                + "public protocol CloudKitSyncEngineServiceDriving",
            "    @_spi(CloudKitInternalSupport)\n    public init(",
            "    @_spi(CloudKitInternalSupport)\n"
                + "    public func requestSynchronization()",
        ] {
            XCTAssertTrue(
                source.contains(declaration),
                "missing SPI fence: \(declaration)"
            )
        }
    }

    func testCloudKitProductionQAAndRedactionLiveOnlyInInternalSupport()
        throws
    {
        for sourceName in [
            "CloudKitProductionQAShadowGuard.swift",
            "CloudKitProductionQAShadowLedger.swift",
            "CloudKitRedactionReplacementVerifier.swift",
        ] {
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: repositoryRoot.appendingPathComponent(
                        "Sources/LocalJournalCloudKitInternalSupport/"
                            + sourceName
                    ).path
                ),
                "missing support-only source: \(sourceName)"
            )
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: repositoryRoot.appendingPathComponent(
                        "Sources/LocalJournalCloudKit/" + sourceName
                    ).path
                ),
                "shipping CloudKit must not own QA/redaction: \(sourceName)"
            )
        }

        for testPath in [
            "Tests/LocalJournalCloudKitTests/"
                + "Phase8CloudKitProductionQAShadowGuardTests.swift",
            "Tests/LocalJournalCloudKitTests/"
                + "Phase8CloudKitProductionQAShadowLedgerTests.swift",
            "Tests/LocalJournalCloudKitTests/"
                + "Phase6CloudKitRedactionReplacementTests.swift",
        ] {
            XCTAssertTrue(
                try text(testPath).contains(
                    "@testable import LocalJournalCloudKitInternalSupport"
                ),
                "test must explicitly import non-product support: \(testPath)"
            )
        }
    }

    func testSimpleMediaUITestHooksRequireUITestCompilationCondition()
        throws
    {
        for relativePath in [
            "Sources/LocalJournalApp/AssetThumbnailView.swift",
            "Sources/LocalJournalApp/EntriesFeatureView.swift",
            "Sources/LocalJournalApp/MediaPreviewView.swift",
        ] {
            let lines = try text(relativePath).split(
                separator: "\n",
                omittingEmptySubsequences: false
            )
            var conditionalStack: [(condition: String, isActive: Bool)] = []
            for (offset, lineSlice) in lines.enumerated() {
                let line = String(lineSlice)
                let trimmed = line.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                if trimmed.hasPrefix("#if ") {
                    conditionalStack.append((trimmed, true))
                    continue
                }
                if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                    if !conditionalStack.isEmpty {
                        conditionalStack[conditionalStack.count - 1].isActive = false
                    }
                    continue
                }
                if trimmed == "#endif" {
                    if !conditionalStack.isEmpty {
                        conditionalStack.removeLast()
                    }
                    continue
                }
                guard line.contains("LOCALJOURNAL_UI_TEST_") else {
                    continue
                }
                let isPhotoKitDisable = line.contains(
                    "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"
                )
                let requiredCondition = isPhotoKitDisable
                    ? "#if UI_TEST_SUPPORT || "
                        + "LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT"
                    : "#if UI_TEST_SUPPORT"
                XCTAssertTrue(
                    conditionalStack.contains(where: {
                        $0.isActive && $0.condition == requiredCondition
                    }),
                    "\(relativePath):\(offset + 1) UI-test environment hook "
                        + "must compile only in its exact dedicated domain"
                )
            }
        }
    }

    func testAppModelUITestControlEnvironmentHooksRequireDedicatedHostCompilation()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let editor = try text(
            "Sources/LocalJournalApp/EditorFeatureView.swift"
        )
        let project = try text("project.yml")
        let startMarker =
            "    var shouldExposeUITestSelectOtherEntryControl: Bool {"
        let endMarker =
            "\n#if UI_TEST_SUPPORT\n"
            + "    func forceTimelineRootFenceForUITest() async {"
        let start = try XCTUnwrap(appModel.range(of: startMarker))
        let tail = appModel[start.lowerBound...]
        let end = try XCTUnwrap(tail.range(of: endMarker))
        let region = String(tail[..<end.lowerBound])
        let environmentHooks = [
            "LOCALJOURNAL_UI_TEST_DIRTY_SELECTION",
            "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_TIMEOUT",
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_RETURN_BARRIER",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_OBSERVABILITY",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_DISCARD_FLOOR",
            "LOCALJOURNAL_UI_TEST_METADATA_ADMISSION_BARRIER",
            "LOCALJOURNAL_UI_TEST_SAVE_CALLBACK_COUNT",
            "LOCALJOURNAL_UI_TEST_OTHER_ENTRY_TITLE",
            "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_HELD_ADMISSION_DELAY_MS",
        ]

        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }

        var conditionalStack: [ConditionalFrame] = []
        var observed: [String] = []
        for (offset, lineSlice) in region.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            for hook in environmentHooks where line.contains(hook) {
                observed.append(hook)
                let uiFrames = conditionalStack.filter(
                    \.isExactUITestSupport
                )
                XCTAssertTrue(
                    uiFrames.contains(where: \.isActiveBranch)
                        && uiFrames.allSatisfy(\.isActiveBranch),
                    "AppModel control region line \(offset + 1) \(hook) "
                        + "must compile only in the exact active "
                        + "#if UI_TEST_SUPPORT branch"
                )
            }
        }

        XCTAssertEqual(observed, environmentHooks)

        func bracedDeclaration(
            _ marker: String,
            in source: String
        ) throws -> String {
            let declarationStart = try XCTUnwrap(source.range(of: marker))
            let suffix = source[declarationStart.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(
                            suffix[...index]
                        )
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        for propertyMarker in [
            "var shouldExposeUITestSelectOtherEntryControl: Bool",
            "var shouldExposeUITestRootCloseTimeoutControl: Bool",
            "var shouldExposeUITestTimelineRootFenceControl: Bool",
            "var shouldExposeUITestDraftRecoveryBarrierControl: Bool",
            "var shouldExposeUITestDraftRecoveryObservability: Bool",
            "var shouldExposeUITestDraftRecoveryDiscardFloorControl: Bool",
            "var shouldExposeUITestMetadataAdmissionBarrierControl: Bool",
            "var shouldExposeUITestSaveEntryCallCount: Bool",
        ] {
            let declaration = try bracedDeclaration(
                propertyMarker,
                in: region
            )
            XCTAssertTrue(
                declaration.contains("#if UI_TEST_SUPPORT")
                    && declaration.contains(
                        "#else\n        false\n        #endif"
                    ),
                "\(propertyMarker) must have an exact shipping false fallback"
            )
        }

        for methodMarker in [
            "func selectOtherEntryForUITest() async",
            "func forceRootCloseDrainTimeoutForUITest() async",
        ] {
            let declaration = try bracedDeclaration(
                methodMarker,
                in: region
            )
            XCTAssertTrue(
                declaration.contains("#if UI_TEST_SUPPORT")
                    && declaration.contains(
                        "#else\n        return\n        #endif"
                    ),
                "\(methodMarker) must have an exact shipping no-op fallback"
            )
        }

        let rootMutationDrainTimeout = try bracedDeclaration(
            "private var rootMutationDrainTimeout: Duration",
            in: appModel
        )
        XCTAssertTrue(
            rootMutationDrainTimeout.contains(
                "#if UI_TEST_SUPPORT"
            )
                && rootMutationDrainTimeout.contains(
                    "\"LOCALJOURNAL_UI_TEST_ROOT_CLOSE_TIMEOUT_MS\""
                )
                && rootMutationDrainTimeout.contains(
                    "#else\n        return .seconds(8)\n        #endif"
                ),
            "root mutation drain-timeout hook must compile only for the "
                + "dedicated UI-test host and remain eight seconds in shipping"
        )

        let editorCallers = [
            ("model.shouldExposeUITestSelectOtherEntryControl", 1),
            ("model.selectOtherEntryForUITest()", 1),
            ("model.shouldExposeUITestRootCloseTimeoutControl", 3),
            ("model.forceRootCloseDrainTimeoutForUITest()", 2),
        ]
        var editorCallerCounts = Dictionary(
            uniqueKeysWithValues: editorCallers.map { ($0.0, 0) }
        )
        conditionalStack = []
        for (offset, lineSlice) in editor.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            for (caller, _) in editorCallers where line.contains(caller) {
                editorCallerCounts[caller, default: 0] += 1
                let uiFrames = conditionalStack.filter(
                    \.isExactUITestSupport
                )
                XCTAssertTrue(
                    uiFrames.contains(where: \.isActiveBranch)
                        && uiFrames.allSatisfy(\.isActiveBranch),
                    "EditorFeatureView line \(offset + 1) \(caller) "
                        + "must compile only in the exact active "
                        + "#if UI_TEST_SUPPORT branch"
                )
            }
        }
        for (caller, expectedCount) in editorCallers {
            XCTAssertEqual(editorCallerCounts[caller], expectedCount)
        }

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(
                block.contains("SWIFT_ACTIVE_COMPILATION_CONDITIONS:")
                    && block.contains("UI_TEST_SUPPORT"),
                "\(host) must compile dedicated UI-test support"
            )
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(
                block.contains("UI_TEST_SUPPORT"),
                "\(product) must not compile dedicated UI-test support"
            )
        }
    }

    func testAppModelEntryLoadDelayEnvironmentHookRequiresDedicatedHostCompilation()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let declarationMarker =
            "nonisolated private static var uiTestEntryLoadDelaySeconds: "
            + "TimeInterval"
        let declarationStart = try XCTUnwrap(
            appModel.range(of: declarationMarker)
        )
        let suffix = appModel[declarationStart.lowerBound...]
        let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
        var depth = 0
        var index = opening
        var declaration = ""
        while index < suffix.endIndex {
            switch suffix[index] {
            case "{":
                depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    declaration = String(suffix[...index])
                    index = suffix.endIndex
                    continue
                }
            default:
                break
            }
            index = suffix.index(after: index)
        }
        XCTAssertFalse(declaration.isEmpty)

        let environmentHook =
            "LOCALJOURNAL_UI_TEST_ENTRY_LOAD_DELAY_SECONDS"
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var conditionalStack: [ConditionalFrame] = []
        var hookCount = 0
        for (offset, lineSlice) in declaration.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            guard line.contains(environmentHook) else { continue }
            hookCount += 1
            let uiFrames = conditionalStack.filter(
                \.isExactUITestSupport
            )
            XCTAssertTrue(
                uiFrames.contains(where: \.isActiveBranch)
                    && uiFrames.allSatisfy(\.isActiveBranch),
                "AppModel entry-load delay line \(offset + 1) must "
                    + "compile only in the exact active "
                    + "#if UI_TEST_SUPPORT branch"
            )
        }

        XCTAssertEqual(hookCount, 1)
        XCTAssertTrue(
            declaration.contains(
                "let seconds = TimeInterval(rawValue)"
            ),
            "dedicated host must preserve TimeInterval parsing"
        )
        XCTAssertTrue(
            declaration.contains(
                "return max(0, min(seconds, 60))"
            ),
            "dedicated host must preserve the exact 0-through-60 clamp"
        )
        XCTAssertTrue(
            declaration.contains(
                "#else\n        return 0\n        #endif"
            ),
            "entry-load delay must have an exact shipping return-0 fallback"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "Self.uiTestEntryLoadDelaySeconds"
            ).count - 1,
            1,
            "reloadAll must remain the sole entry-load delay caller"
        )
    }

    func testAppModelSelectedEntryMutationDelayEnvironmentHookRequiresDedicatedHostCompilation()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let project = try text("project.yml")

        func bracedDeclaration(_ marker: String) throws -> String {
            let start = try XCTUnwrap(appModel.range(of: marker))
            let suffix = appModel[start.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(suffix[...index])
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        let declarationMarker =
            "nonisolated private static var "
            + "uiTestSelectedEntryMutationDelayNanoseconds: UInt64"
        let declaration = try bracedDeclaration(declarationMarker)
        let environmentHook =
            "LOCALJOURNAL_UI_TEST_SELECTED_MUTATION_DELAY_MS"
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var conditionalStack: [ConditionalFrame] = []
        var hookCount = 0
        for (offset, lineSlice) in declaration.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            guard line.contains(environmentHook) else { continue }
            hookCount += 1
            let uiFrames = conditionalStack.filter(
                \.isExactUITestSupport
            )
            XCTAssertTrue(
                uiFrames.contains(where: \.isActiveBranch)
                    && uiFrames.allSatisfy(\.isActiveBranch),
                "selected-entry mutation delay line \(offset + 1) must "
                    + "compile only in the exact active "
                    + "#if UI_TEST_SUPPORT branch"
            )
        }

        XCTAssertEqual(hookCount, 1)
        XCTAssertTrue(declaration.contains("let milliseconds = UInt64(raw)"))
        XCTAssertTrue(
            declaration.contains(
                "return min(milliseconds, 5_000) * 1_000_000"
            )
        )
        XCTAssertTrue(
            declaration.contains(
                "#else\n        return 0\n        #endif"
            ),
            "selected-entry mutation delay needs exact shipping return 0"
        )
        for excludedFlag in [
            "LOCALJOURNAL_LOCAL_BUILD",
            "LOCALJOURNAL_VISUAL_SUPPORT",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE",
            "LOCALJOURNAL_UI_TEST_ROOT_",
            "LOCALJOURNAL_PHOTOKIT_AUDIT",
        ] {
            XCTAssertFalse(
                declaration.contains(excludedFlag),
                "selected-entry delay captured excluded flag \(excludedFlag)"
            )
        }

        let helper = try bracedDeclaration(
            "private func applyUITestSelectedEntryMutationDelayIfNeeded() async"
        )
        XCTAssertEqual(
            helper.components(
                separatedBy: "Self.uiTestSelectedEntryMutationDelayNanoseconds"
            ).count - 1,
            1
        )
        XCTAssertTrue(helper.contains("nanoseconds > 0"))
        XCTAssertTrue(
            helper.contains(
                "Self.isIsolatedUITestJournalRoot(store.rootURL)"
            )
        )
        XCTAssertTrue(
            helper.contains(
                "try? await scheduler.sleep(nanoseconds: nanoseconds)"
            )
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "Self.uiTestSelectedEntryMutationDelayNanoseconds"
            ).count - 1,
            1,
            "delay declaration must have one reader"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy:
                    "applyUITestSelectedEntryMutationDelayIfNeeded()"
            ).count - 1,
            3,
            "delay helper must have its declaration and two callers"
        )
        for callerMarker in [
            "func setSelectedEntryStarred(_ isStarred: Bool)",
            "private func mutateEntry(",
        ] {
            let caller = try bracedDeclaration(callerMarker)
            XCTAssertEqual(
                caller.components(
                    separatedBy:
                        "await applyUITestSelectedEntryMutationDelayIfNeeded()"
                ).count - 1,
                1,
                "missing exact selected-entry delay caller in \(callerMarker)"
            )
        }

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(block.contains("UI_TEST_SUPPORT"))
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("UI_TEST_SUPPORT"))
        }
    }

    func testAppModelSaveDelayEnvironmentHookRequiresDedicatedHostCompilation()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let project = try text("project.yml")

        func bracedDeclaration(_ marker: String) throws -> String {
            let start = try XCTUnwrap(appModel.range(of: marker))
            let suffix = appModel[start.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(suffix[...index])
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        let helperMarker =
            "private func uiTestDraftSaveDelayNanoseconds() -> UInt64?"
        let helper = try bracedDeclaration(helperMarker)
        let environmentHook = "LOCALJOURNAL_UI_TEST_SAVE_DELAY_MS"
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var conditionalStack: [ConditionalFrame] = []
        var hookCount = 0
        for (offset, lineSlice) in helper.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            guard line.contains(environmentHook) else { continue }
            hookCount += 1
            let uiFrames = conditionalStack.filter(
                \.isExactUITestSupport
            )
            XCTAssertTrue(
                uiFrames.contains(where: \.isActiveBranch)
                    && uiFrames.allSatisfy(\.isActiveBranch),
                "save delay line \(offset + 1) must compile only in "
                    + "the exact active #if UI_TEST_SUPPORT branch"
            )
        }

        XCTAssertEqual(hookCount, 1)
        XCTAssertTrue(
            helper.contains(
                "Self.isIsolatedUITestJournalRoot(store.rootURL)"
            )
        )
        XCTAssertTrue(
            helper.contains("let milliseconds = UInt64(rawValue)")
        )
        XCTAssertTrue(
            helper.contains(
                "return min(milliseconds, 10_000) * 1_000_000"
            )
        )
        XCTAssertTrue(
            helper.contains(
                "#else\n        return nil\n        #endif"
            ),
            "save delay needs an exact shipping return-nil fallback"
        )
        for excludedFlag in [
            "LOCALJOURNAL_LOCAL_BUILD",
            "LOCALJOURNAL_VISUAL_SUPPORT",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE",
            "LOCALJOURNAL_UI_TEST_ROOT_",
            "LOCALJOURNAL_PHOTOKIT_AUDIT",
        ] {
            XCTAssertFalse(
                helper.contains(excludedFlag),
                "save delay captured excluded flag \(excludedFlag)"
            )
        }

        let saveEntry = try bracedDeclaration(
            "func saveEntry(\n        entryID: String,"
        )
        let delayBlock = try bracedDeclaration(
            "if let delayNanoseconds = uiTestDraftSaveDelayNanoseconds(),"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "uiTestDraftSaveDelayNanoseconds()"
            ).count - 1,
            2,
            "save delay helper must have only its declaration and sole caller"
        )
        XCTAssertEqual(
            saveEntry.components(
                separatedBy: "uiTestDraftSaveDelayNanoseconds()"
            ).count - 1,
            1,
            "saveEntry must remain the sole save-delay caller"
        )
        XCTAssertTrue(
            delayBlock.contains(
                "if let delayNanoseconds = "
                    + "uiTestDraftSaveDelayNanoseconds(),\n"
                    + "           !didInjectUITestSaveDelay {"
            )
        )
        XCTAssertTrue(
            delayBlock.contains(
                "didInjectUITestSaveDelay = true\n"
                    + "            do {\n"
                    + "                try await scheduler.sleep("
                    + "nanoseconds: delayNanoseconds)"
            ),
            "one-shot flag must remain set before scheduler sleep"
        )
        XCTAssertTrue(
            delayBlock.contains(
                "catch {\n"
                    + "                statusMessage = \"The delayed test "
                    + "save was cancelled. Your draft was preserved.\"\n"
                    + "                return .failed"
            ),
            "cancellation must fail while preserving the draft"
        )

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(block.contains("UI_TEST_SUPPORT"))
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("UI_TEST_SUPPORT"))
        }
    }

    func testAppModelMetadataAdmissionDelayEnvironmentHookRequiresDedicatedHostCompilation()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let project = try text("project.yml")

        func bracedDeclaration(_ marker: String) throws -> String {
            let start = try XCTUnwrap(appModel.range(of: marker))
            let suffix = appModel[start.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(suffix[...index])
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        func assertOrdered(
            _ needles: [String],
            in source: String,
            message: String
        ) {
            var lowerBound = source.startIndex
            for needle in needles {
                guard let range = source.range(
                    of: needle,
                    range: lowerBound..<source.endIndex
                ) else {
                    XCTFail("\(message): missing or out of order: \(needle)")
                    return
                }
                lowerBound = range.upperBound
            }
        }

        let helperMarker =
            "private func applyUITestMetadataAdmissionDelayIfNeeded() async"
        let helper = try bracedDeclaration(helperMarker)
        let environmentHook =
            "LOCALJOURNAL_UI_TEST_METADATA_ADMISSION_DELAY_MS"
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var conditionalStack: [ConditionalFrame] = []
        var hookCount = 0
        for (offset, lineSlice) in helper.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).enumerated() {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            guard line.contains(environmentHook) else { continue }
            hookCount += 1
            let uiFrames = conditionalStack.filter(
                \.isExactUITestSupport
            )
            XCTAssertTrue(
                uiFrames.contains(where: \.isActiveBranch)
                    && uiFrames.allSatisfy(\.isActiveBranch),
                "metadata-admission delay line \(offset + 1) must "
                    + "compile only in the exact active "
                    + "#if UI_TEST_SUPPORT branch"
            )
        }

        XCTAssertEqual(hookCount, 1)
        XCTAssertTrue(
            helper.hasPrefix(
                helperMarker + " {\n"
                    + "        guard "
                    + "Self.isIsolatedUITestJournalRoot(store.rootURL) "
                    + "else { return }"
            ),
            "isolated-root guard must remain the leading helper fence"
        )
        XCTAssertTrue(
            helper.contains("let milliseconds = UInt64(raw)")
        )
        XCTAssertTrue(
            helper.contains(
                "nanoseconds: min(milliseconds, 5_000) * 1_000_000"
            )
        )
        XCTAssertTrue(
            helper.contains(
                "#else\n        return\n        #endif"
            ),
            "metadata-admission delay needs an exact product return"
        )
        for excludedFlag in [
            "LOCALJOURNAL_LOCAL_BUILD",
            "LOCALJOURNAL_VISUAL_SUPPORT",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE",
            "LOCALJOURNAL_UI_TEST_ROOT_",
            "LOCALJOURNAL_PHOTOKIT_AUDIT",
        ] {
            XCTAssertFalse(
                helper.contains(excludedFlag),
                "metadata-admission delay captured excluded flag "
                    + excludedFlag
            )
        }

        let barrierBranch = try bracedDeclaration(
            "if shouldExposeUITestMetadataAdmissionBarrierControl {"
        )
        assertOrdered(
            [
                "guard !didEnterUITestMetadataAdmissionBarrier "
                    + "else { return }",
                "didEnterUITestMetadataAdmissionBarrier = true",
                "isUITestMetadataAdmissionBarrierWaiting = true",
                "await uiTestMetadataAdmissionBarrier.wait()",
                "isUITestMetadataAdmissionBarrierWaiting = false",
                "return",
            ],
            in: barrierBranch,
            message: "metadata barrier one-shot/wait/reset sequence changed"
        )
        XCTAssertFalse(
            barrierBranch.contains(environmentHook),
            "barrier branch must not depend on the scalar delay marker"
        )

        let execute = try bracedDeclaration(
            "private func executeRepositoryMutation("
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy:
                    "applyUITestMetadataAdmissionDelayIfNeeded()"
            ).count - 1,
            2,
            "metadata-admission helper must have one sole caller"
        )
        XCTAssertEqual(
            execute.components(
                separatedBy:
                    "await applyUITestMetadataAdmissionDelayIfNeeded()"
            ).count - 1,
            1,
            "executeRepositoryMutation must own the sole await"
        )
        XCTAssertTrue(
            execute.contains(
                "if requiresCleanEditorDraft {\n"
                    + "            if "
                    + "usesUITestMetadataAdmissionBarrier\n"
                    + "                || "
                    + "!shouldExposeUITestMetadataAdmissionBarrierControl "
                    + "{\n"
                    + "                await "
                    + "applyUITestMetadataAdmissionDelayIfNeeded()\n"
                    + "            }\n"
                    + "            guard !Task.isCancelled else "
                    + "{ return nil }"
            ),
            "clean-draft suspension and cancellation boundary changed"
        )
        XCTAssertTrue(
            execute.contains(
                "if usesUITestMetadataAdmissionBarrier,\n"
                    + "           "
                    + "shouldExposeUITestMetadataAdmissionBarrierControl "
                    + "{\n"
                    + "            "
                    + "didUITestMetadataAdmissionRejectDirtyDraft = false"
            )
        )
        XCTAssertTrue(
            execute.contains(
                "if usesUITestMetadataAdmissionBarrier,\n"
                    + "               hasUnsavedEditorDraft,\n"
                    + "               "
                    + "shouldExposeUITestMetadataAdmissionBarrierControl "
                    + "{\n"
                    + "                "
                    + "didUITestMetadataAdmissionRejectDirtyDraft = true"
            )
        )
        let suspension = try XCTUnwrap(
            execute.range(
                of: "await applyUITestMetadataAdmissionDelayIfNeeded()"
            )
        )
        let beforeSuspension = String(execute[..<suspension.lowerBound])
        for forbiddenBeforeSuspension in [
            "mutationAdmissionGate.acquire(",
            "recordJournalMutationState(",
            "operation(context.mutations)",
            "consumeRepositoryResolution(",
        ] {
            XCTAssertFalse(
                beforeSuspension.contains(forbiddenBeforeSuspension),
                "authority/repository mutation moved before suspension: "
                    + forbiddenBeforeSuspension
            )
        }
        assertOrdered(
            [
                "await applyUITestMetadataAdmissionDelayIfNeeded()",
                "guard !Task.isCancelled else { return nil }",
                "mutationAdmissionGate.acquire(",
                "recordJournalMutationState(",
                "operation(context.mutations)",
            ],
            in: execute,
            message: "metadata suspension must precede authority mutation"
        )

        let starredMutation = try bracedDeclaration(
            "private func setEntryStarred(_ isStarred: Bool, "
                + "target: EntryMutationTarget) async"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "usesUITestMetadataAdmissionBarrier: true"
            ).count - 1,
            1
        )
        XCTAssertTrue(
            starredMutation.contains(
                "requiresCleanEditorDraft: true,\n"
                    + "            "
                    + "usesUITestMetadataAdmissionBarrier: true"
            ),
            "metadata barrier consumer must retain clean-draft admission"
        )

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(block.contains("UI_TEST_SUPPORT"))
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("UI_TEST_SUPPORT"))
        }
    }

    func testAppModelTagOverflowSeederRequiresDedicatedHostCompilationAndTaskOwnedFixtureContract()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let project = try text("project.yml")
        let mobileUITests = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )

        func bracedDeclaration(
            in source: String,
            marker: String
        ) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker))
            let suffix = source[start.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(suffix[...index])
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        func assertOrdered(
            _ needles: [String],
            in source: String,
            message: String
        ) {
            var lowerBound = source.startIndex
            for needle in needles {
                guard let range = source.range(
                    of: needle,
                    range: lowerBound..<source.endIndex
                ) else {
                    XCTFail("\(message): missing or out of order: \(needle)")
                    return
                }
                lowerBound = range.upperBound
            }
        }

        let helperMarker =
            "private func seedUITestTagOverflowEntriesIfNeeded() async"
        let helper = try bracedDeclaration(
            in: appModel,
            marker: helperMarker
        )
        let environmentHook = "LOCALJOURNAL_UI_TEST_TAG_OVERFLOW"
        let hostOnlyNeedles = [
            environmentHook: 1,
            "10000000-0000-4000-8000-000000000004": 1,
            "10000000-0000-4000-8000-000000000005": 1,
            "versionedState.entry(logicalID: EntryID(rawValue:": 2,
            "performRepositoryMutation(": 2,
            "await service.create(": 2,
        ]
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var conditionalStack: [ConditionalFrame] = []
        var actualCounts = Dictionary(
            uniqueKeysWithValues: hostOnlyNeedles.keys.map { ($0, 0) }
        )
        var allFixtureLinesAreHostOnly = true
        for lineSlice in helper.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            for needle in hostOnlyNeedles.keys {
                let occurrences = line.components(
                    separatedBy: needle
                ).count - 1
                guard occurrences > 0 else { continue }
                actualCounts[needle, default: 0] += occurrences
                let uiFrames = conditionalStack.filter(
                    \.isExactUITestSupport
                )
                if !uiFrames.contains(where: \.isActiveBranch)
                    || !uiFrames.allSatisfy(\.isActiveBranch) {
                    allFixtureLinesAreHostOnly = false
                }
            }
        }

        XCTAssertEqual(actualCounts, hostOnlyNeedles)
        XCTAssertTrue(
            allFixtureLinesAreHostOnly
                && helper.hasPrefix(
                    helperMarker + " {\n        #if UI_TEST_SUPPORT"
                ),
            "the entire tag-overflow fixture must begin inside the exact "
                + "active #if UI_TEST_SUPPORT branch"
        )
        XCTAssertTrue(
            helper.hasSuffix(
                "        #else\n"
                    + "        return\n"
                    + "        #endif\n"
                    + "    }"
            ),
            "tag-overflow seeder needs an exact product return fallback"
        )
        XCTAssertTrue(
            helper.contains(
                "Self.isIsolatedUITestJournalRoot(store.rootURL)"
            )
        )
        for excludedFlag in [
            "LOCALJOURNAL_LOCAL_BUILD",
            "LOCALJOURNAL_VISUAL_SUPPORT",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE",
            "LOCALJOURNAL_UI_TEST_ROOT_",
            "LOCALJOURNAL_PHOTOKIT_AUDIT",
            "LOCALJOURNAL_CLOUDKIT_AUDIT",
            "LOCALJOURNAL_EXTERNAL",
            "ALLOW_REAL_",
        ] {
            XCTAssertFalse(
                helper.contains(excludedFlag),
                "tag-overflow seeder captured excluded control "
                    + excludedFlag
            )
        }

        for requiredFixture in [
            "let calendar = Calendar(identifier: .gregorian)",
            "DateComponents(year: 2026, month: 6, day: 20)",
            "byAdding: .day,\n            value: -1,",
            "let overflowTags = (2...13).map {",
            "String(format: \"#tag%02d\", $0)",
            "[\"Canonical #aurora menu fixture.\"] + overflowTags",
            "title: \"Tagged aurora menu fixture\"",
            "body: taggedBody",
            "title: \"Untagged menu fixture\"",
            "body: \"This canonical entry has no hashtags.\"",
        ] {
            XCTAssertTrue(
                helper.contains(requiredFixture),
                "tag-overflow fixture changed: \(requiredFixture)"
            )
        }
        XCTAssertEqual(
            helper.components(
                separatedBy:
                    "if versionedState.entry(logicalID: EntryID(rawValue:"
            ).count - 1,
            2,
            "both fixture members need independent idempotence checks"
        )
        XCTAssertTrue(
            helper.contains(
                "EntryID(rawValue: taggedUUID)) == nil"
            )
        )
        XCTAssertTrue(
            helper.contains(
                "EntryID(rawValue: untaggedUUID)) == nil"
            )
        )
        XCTAssertFalse(
            helper.contains("LOCALJOURNAL_UI_TEST_ON_THIS_DAY_DUPLICATE"),
            "tag fixture must not opt into the colliding duplicate lane"
        )

        let start = try bracedDeclaration(
            in: appModel,
            marker: "func start() async"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "seedUITestTagOverflowEntriesIfNeeded()"
            ).count - 1,
            2,
            "tag-overflow seeder must have one declaration and startup call"
        )
        XCTAssertEqual(
            start.components(
                separatedBy:
                    "await seedUITestTagOverflowEntriesIfNeeded()"
            ).count - 1,
            1,
            "startup must remain the sole seeder caller"
        )
        assertOrdered(
            [
                "await seedUITestOnThisDayEntryIfNeeded()",
                "await seedUITestTagOverflowEntriesIfNeeded()",
                "await seedUITestTimelineScrollEntriesIfNeeded()",
            ],
            in: start,
            message: "startup seeder ordering changed"
        )

        let consumerMarker =
            "func testMobileHeaderMoreTagFilterShowsTaggedEntriesOnly() "
                + "throws"
        let consumer = try bracedDeclaration(
            in: mobileUITests,
            marker: consumerMarker
        )
        XCTAssertEqual(
            mobileUITests.components(
                separatedBy:
                    "testMobileHeaderMoreTagFilterShowsTaggedEntriesOnly"
            ).count - 1,
            1
        )
        XCTAssertEqual(
            mobileUITests.components(
                separatedBy: environmentHook
            ).count - 1,
            1,
            "tag-overflow marker must have one exact UI consumer"
        )
        XCTAssertEqual(
            consumer.components(separatedBy: environmentHook).count - 1,
            1
        )
        XCTAssertFalse(
            consumer.contains(
                "LOCALJOURNAL_UI_TEST_ON_THIS_DAY_DUPLICATE"
            ),
            "tag-filter consumer must not combine the duplicate-day fixture"
        )
        XCTAssertTrue(consumer.contains("Tagged aurora menu fixture"))
        XCTAssertTrue(consumer.contains("Untagged menu fixture"))

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(block.contains("UI_TEST_SUPPORT"))
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("UI_TEST_SUPPORT"))
        }
    }

    func testAppModelMediaFilterSeederRequiresDedicatedHostCompilationAndTaskOwnedFixtureContract()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let project = try text("project.yml")
        let mobileUITests = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUITests = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )

        func bracedDeclaration(
            in source: String,
            marker: String
        ) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker))
            let suffix = source[start.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(suffix[...index])
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        func readableFiles(under relativePath: String)
            -> [(path: String, text: String)]
        {
            let root = repositoryRoot.appendingPathComponent(
                relativePath,
                isDirectory: true
            )
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            var files: [(path: String, text: String)] = []
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]
                ).isRegularFile) == true,
                      let contents = try? String(
                        contentsOf: url,
                        encoding: .utf8
                      )
                else { continue }
                let prefix = repositoryRoot.path + "/"
                let path = url.path.hasPrefix(prefix)
                    ? String(url.path.dropFirst(prefix.count))
                    : url.path
                files.append((path, contents))
            }
            return files
        }

        let helperMarker =
            "private func seedUITestMediaFilterEntriesIfNeeded() async"
        let helper = try bracedDeclaration(
            in: appModel,
            marker: helperMarker
        )
        let filterKey = "LOCALJOURNAL_UI_TEST_MEDIA_FILTER"
        let previewKey = "LOCALJOURNAL_UI_TEST_MEDIA_PREVIEW_SEQUENCE"
        let hostOnlyNeedles = [
            filterKey: 1,
            previewKey: 1,
            "10000000-0000-4000-8000-000000000001": 1,
            "10000000-0000-4000-8000-000000000002": 1,
            "MediaRef(": 2,
            "availabilityStatus: .unavailable": 2,
            "versionedState.entry(logicalID:": 2,
            "performRepositoryMutation(": 2,
            "await service.create(": 2,
        ]
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var conditionalStack: [ConditionalFrame] = []
        var actualCounts = Dictionary(
            uniqueKeysWithValues: hostOnlyNeedles.keys.map { ($0, 0) }
        )
        var allFixtureLinesAreHostOnly = true
        for lineSlice in helper.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            for needle in hostOnlyNeedles.keys {
                let occurrences = line.components(
                    separatedBy: needle
                ).count - 1
                guard occurrences > 0 else { continue }
                actualCounts[needle, default: 0] += occurrences
                let uiFrames = conditionalStack.filter(
                    \.isExactUITestSupport
                )
                if !uiFrames.contains(where: \.isActiveBranch)
                    || !uiFrames.allSatisfy(\.isActiveBranch) {
                    allFixtureLinesAreHostOnly = false
                }
            }
        }

        XCTAssertEqual(actualCounts, hostOnlyNeedles)
        XCTAssertTrue(
            allFixtureLinesAreHostOnly
                && helper.hasPrefix(
                    helperMarker + " {\n        #if UI_TEST_SUPPORT"
                ),
            "the entire media-filter fixture must begin inside exact "
                + "active #if UI_TEST_SUPPORT"
        )
        XCTAssertTrue(
            helper.hasSuffix(
                "        #else\n"
                    + "        return\n"
                    + "        #endif\n"
                    + "    }"
            ),
            "media-filter seeder needs exact product return fallback"
        )
        func index(of needle: String) -> String.Index? {
            helper.range(of: needle)?.lowerBound
        }
        let rootFence =
            "guard Self.isIsolatedUITestJournalRoot(store.rootURL) "
                + "else { return }"
        XCTAssertTrue(
            index(of: rootFence).map { rootIndex in
                [
                    index(of: filterKey),
                    index(of: previewKey),
                    index(of: "let calendar = Calendar(identifier:"),
                    index(of: "performRepositoryMutation("),
                ].allSatisfy { candidate in
                    candidate.map { rootIndex < $0 } == true
                }
            } == true,
            "isolated-root guard must precede both key reads, fixture "
                + "construction, and mutation"
        )

        XCTAssertEqual(
            appModel.components(separatedBy: filterKey).count - 1,
            1
        )
        XCTAssertEqual(
            appModel.components(separatedBy: previewKey).count - 1,
            1
        )
        XCTAssertEqual(helper.components(separatedBy: filterKey).count - 1, 1)
        XCTAssertEqual(helper.components(separatedBy: previewKey).count - 1, 1)
        let sourceReaders = readableFiles(under: "Sources").filter {
            $0.text.contains(filterKey) || $0.text.contains(previewKey)
        }
        XCTAssertEqual(
            Set(sourceReaders.map(\.path)),
            Set(["Sources/LocalJournalApp/AppModel.swift"])
        )

        for excluded in [
            "LOCALJOURNAL_LOCAL_BUILD",
            "LOCALJOURNAL_VISUAL_SUPPORT",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE",
            "LOCALJOURNAL_UI_TEST_ROOT_",
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING_REJECT",
            "LOCALJOURNAL_UI_TEST_PENDING_SAVE",
            "LOCALJOURNAL_CLOUDKIT",
            "PHPhotoLibrary",
            "mediaLibrary.",
            "requestAuthorization(",
            "performChanges(",
        ] {
            XCTAssertFalse(
                helper.contains(excluded),
                "media-filter fixture captured excluded control/call "
                    + excluded
            )
        }
        for requiredFixture in [
            "let calendar = Calendar(identifier: .gregorian)",
            "DateComponents(year: 2026, month: 6, day: 22)",
            "calendar.date(byAdding: .day, value: -1, to: baseDate)",
            "globalKey: \"ui-test-main-media-filter-photo\"",
            "filename: \"ui-test-main-media-filter-photo.heic\"",
            "pixelWidth: 3024",
            "pixelHeight: 4032",
            "availabilityDetail: \"UI test media filter fixture\"",
            "globalKey: \"ui-test-main-media-filter-photo-second\"",
            "filename: \"ui-test-main-media-filter-photo-second.heic\"",
            "pixelWidth: 4032",
            "pixelHeight: 3024",
            "availabilityDetail: \"UI test media preview sequence fixture\"",
            "title: \"Media filter visible\"",
            "body: \"This entry has media refs and should appear in "
                + "Days With Media.\"",
            "mediaRefs: seededMediaRefs",
            "title: \"Media filter hidden text\"",
            "body: \"This entry has no media refs and should not appear "
                + "in Days With Media.\"",
        ] {
            XCTAssertTrue(
                helper.contains(requiredFixture),
                "media-filter fixture changed: \(requiredFixture)"
            )
        }
        XCTAssertTrue(
            helper.contains(
                "if ProcessInfo.processInfo.environment[\n"
                    + "            \"\(previewKey)\"\n"
                    + "        ] == \"1\" {"
            )
        )
        XCTAssertEqual(
            helper.components(
                separatedBy: "if versionedState.entry(logicalID:"
            ).count - 1,
            2
        )
        XCTAssertTrue(
            helper.contains(
                "versionedState.entry(logicalID: mediaEntryID) == nil"
            )
        )
        XCTAssertTrue(
            helper.contains(
                "versionedState.entry(logicalID: textEntryID) == nil"
            )
        )

        let start = try bracedDeclaration(
            in: appModel,
            marker: "func start() async"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "seedUITestMediaFilterEntriesIfNeeded()"
            ).count - 1,
            2
        )
        XCTAssertEqual(
            start.components(
                separatedBy: "await seedUITestMediaFilterEntriesIfNeeded()"
            ).count - 1,
            1
        )
        var startupCursor = start.startIndex
        for seeder in [
            "await seedUITestMediaFilterEntriesIfNeeded()",
            "await seedUITestForegroundMediaOnlyEntryIfNeeded()",
            "await seedUITestOnThisDayEntryIfNeeded()",
            "await seedUITestTagOverflowEntriesIfNeeded()",
            "await seedUITestTimelineScrollEntriesIfNeeded()",
        ] {
            let range = try XCTUnwrap(
                start.range(
                    of: seeder,
                    range: startupCursor..<start.endIndex
                )
            )
            startupCursor = range.upperBound
        }

        XCTAssertEqual(
            mobileUITests.components(separatedBy: filterKey).count - 1,
            65
        )
        XCTAssertEqual(macUITests.components(separatedBy: filterKey).count - 1, 1)
        XCTAssertEqual(
            mobileUITests.components(separatedBy: previewKey).count - 1,
            1
        )
        XCTAssertEqual(macUITests.components(separatedBy: previewKey).count - 1, 0)
        let previewConsumer = try bracedDeclaration(
            in: mobileUITests,
            marker:
                "func testMobileCanonicalMediaPreviewRemoveAndRestoreCommit()"
        )
        XCTAssertEqual(
            previewConsumer.components(separatedBy: previewKey).count - 1,
            1
        )
        XCTAssertEqual(
            previewConsumer.components(separatedBy: filterKey).count - 1,
            1
        )

        let mobileLaunch = try bracedDeclaration(
            in: mobileUITests,
            marker: "private func launchApp(additionalEnvironment:"
        )
        let macLaunch = try bracedDeclaration(
            in: macUITests,
            marker: "private func launchIsolatedApp("
        )
        for launchHelper in [mobileLaunch, macLaunch] {
            XCTAssertTrue(
                launchHelper.contains("LOCALJOURNAL_UI_TEST_ROOT_SUFFIX")
            )
            XCTAssertTrue(
                launchHelper.contains(
                    "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"
                )
            )
            XCTAssertTrue(
                launchHelper.contains("LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT")
            )
        }

        let configAndScripts = readableFiles(under: "Config")
            + readableFiles(under: "scripts")
        for key in [filterKey, previewKey] {
            for readerForm in [
                "$\(key)",
                "${\(key)}",
                "\(key)=",
                "getenv(\"\(key)\")",
                "os.environ[\"\(key)\"]",
                "ProcessInfo.processInfo.environment[\"\(key)\"]",
            ] {
                XCTAssertFalse(
                    configAndScripts.contains {
                        $0.text.contains(readerForm)
                    },
                    "Config/scripts must not read \(key) via \(readerForm)"
                )
            }
        }

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(block.contains("UI_TEST_SUPPORT"))
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("UI_TEST_SUPPORT"))
        }
    }

    func testAppModelForegroundMediaOnlySeederRequiresDedicatedHostCompilationAndTaskOwnedFixtureContract()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let project = try text("project.yml")
        let mobileUITests = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUITests = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )

        func bracedDeclaration(
            in source: String,
            marker: String
        ) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker))
            let suffix = source[start.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(suffix[...index])
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        func readableFiles(under relativePath: String)
            -> [(path: String, text: String)]
        {
            let root = repositoryRoot.appendingPathComponent(
                relativePath,
                isDirectory: true
            )
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            var files: [(path: String, text: String)] = []
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]
                ).isRegularFile) == true,
                      let contents = try? String(
                        contentsOf: url,
                        encoding: .utf8
                      )
                else { continue }
                let prefix = repositoryRoot.path + "/"
                let path = url.path.hasPrefix(prefix)
                    ? String(url.path.dropFirst(prefix.count))
                    : url.path
                files.append((path, contents))
            }
            return files
        }

        let helperMarker =
            "private func seedUITestForegroundMediaOnlyEntryIfNeeded() async"
        let helper = try bracedDeclaration(
            in: appModel,
            marker: helperMarker
        )
        let fixtureKey = "LOCALJOURNAL_UI_TEST_FOREGROUND_MEDIA_ONLY"
        let fixtureUUID = "10000000-0000-4000-8000-000000000006"
        let hostOnlyNeedles = [
            fixtureKey: 1,
            fixtureUUID: 1,
            "MediaRef(": 1,
            "availabilityStatus: .unavailable": 1,
            "versionedState.entry(logicalID: entryID)": 1,
            "performRepositoryMutation(": 1,
            "await service.create(": 1,
        ]
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var conditionalStack: [ConditionalFrame] = []
        var actualCounts = Dictionary(
            uniqueKeysWithValues: hostOnlyNeedles.keys.map { ($0, 0) }
        )
        var allFixtureLinesAreHostOnly = true
        for lineSlice in helper.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            for needle in hostOnlyNeedles.keys {
                let occurrences = line.components(
                    separatedBy: needle
                ).count - 1
                guard occurrences > 0 else { continue }
                actualCounts[needle, default: 0] += occurrences
                let uiFrames = conditionalStack.filter(
                    \.isExactUITestSupport
                )
                if !uiFrames.contains(where: \.isActiveBranch)
                    || !uiFrames.allSatisfy(\.isActiveBranch) {
                    allFixtureLinesAreHostOnly = false
                }
            }
        }

        XCTAssertEqual(actualCounts, hostOnlyNeedles)
        XCTAssertTrue(
            allFixtureLinesAreHostOnly
                && helper.hasPrefix(
                    helperMarker + " {\n        #if UI_TEST_SUPPORT"
                ),
            "the entire foreground-media fixture must begin inside exact "
                + "active #if UI_TEST_SUPPORT"
        )
        XCTAssertTrue(
            helper.hasSuffix(
                "        #else\n"
                    + "        return\n"
                    + "        #endif\n"
                    + "    }"
            ),
            "foreground-media seeder needs exact product return fallback"
        )
        func index(of needle: String) -> String.Index? {
            helper.range(of: needle)?.lowerBound
        }
        let rootFence =
            "guard Self.isIsolatedUITestJournalRoot(store.rootURL) "
                + "else { return }"
        XCTAssertTrue(
            index(of: rootFence).map { rootIndex in
                [
                    index(of: fixtureKey),
                    index(of: "let calendar = Calendar.current"),
                    index(of: "let mediaRef = MediaRef("),
                    index(of: "performRepositoryMutation("),
                ].allSatisfy { candidate in
                    candidate.map { rootIndex < $0 } == true
                }
            } == true,
            "isolated-root guard must precede the key read, fixture "
                + "construction, and mutation"
        )

        XCTAssertEqual(appModel.components(separatedBy: fixtureKey).count - 1, 1)
        XCTAssertEqual(helper.components(separatedBy: fixtureKey).count - 1, 1)
        let sourceReaders = readableFiles(under: "Sources").filter {
            $0.text.contains(fixtureKey)
        }
        XCTAssertEqual(
            Set(sourceReaders.map(\.path)),
            Set(["Sources/LocalJournalApp/AppModel.swift"])
        )

        for excluded in [
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX",
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING",
            "LOCALJOURNAL_UI_TEST_PENDING_",
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING",
            "LOCALJOURNAL_CLOUDKIT",
            "CloudKit",
            "PHPhotoLibrary",
            "mediaLibrary.",
            "requestAuthorization(",
            "performChanges(",
        ] {
            XCTAssertFalse(
                helper.contains(excluded),
                "foreground-media fixture captured excluded control/call "
                    + excluded
            )
        }
        for requiredFixture in [
            "let calendar = Calendar.current",
            "byAdding: .day,\n            value: -2,",
            "calendar.startOfDay(for: clock.now())",
            "clock.now().addingTimeInterval(-2 * 24 * 60 * 60)",
            fixtureUUID,
            "guard versionedState.entry(logicalID: entryID) == nil else",
            "globalKey: \"ui-test-foreground-media-only\"",
            "creationDate: entryDate.addingTimeInterval(12 * 60 * 60)",
            "mediaType: .photo",
            "filename: \"ui-test-foreground-media-only.heic\"",
            "pixelWidth: 1_320",
            "pixelHeight: 2_868",
            "availabilityStatus: .unavailable",
            "availabilityDetail: \"UI test foreground media-only fixture\"",
            "dateString: DateFormatting.dayString(from: entryDate)",
            "title: \"\"",
            "body: \"\"",
            "mediaRefs: [mediaRef]",
        ] {
            XCTAssertTrue(
                helper.contains(requiredFixture),
                "foreground-media fixture changed: \(requiredFixture)"
            )
        }
        XCTAssertEqual(helper.components(separatedBy: fixtureUUID).count - 1, 1)
        XCTAssertEqual(
            helper.components(
                separatedBy: "guard versionedState.entry(logicalID: entryID) == nil"
            ).count - 1,
            1
        )
        XCTAssertEqual(
            helper.components(separatedBy: "performRepositoryMutation(").count - 1,
            1
        )
        XCTAssertEqual(
            helper.components(separatedBy: "await service.create(").count - 1,
            1
        )

        let start = try bracedDeclaration(
            in: appModel,
            marker: "func start() async"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "seedUITestForegroundMediaOnlyEntryIfNeeded()"
            ).count - 1,
            2
        )
        XCTAssertEqual(
            start.components(
                separatedBy: "await seedUITestForegroundMediaOnlyEntryIfNeeded()"
            ).count - 1,
            1
        )
        var startupCursor = start.startIndex
        for seeder in [
            "await seedUITestMediaFilterEntriesIfNeeded()",
            "await seedUITestForegroundMediaOnlyEntryIfNeeded()",
            "await seedUITestOnThisDayEntryIfNeeded()",
            "await seedUITestTagOverflowEntriesIfNeeded()",
            "await seedUITestTimelineScrollEntriesIfNeeded()",
        ] {
            let range = try XCTUnwrap(
                start.range(
                    of: seeder,
                    range: startupCursor..<start.endIndex
                )
            )
            startupCursor = range.upperBound
        }

        XCTAssertEqual(
            mobileUITests.components(separatedBy: fixtureKey).count - 1,
            1
        )
        XCTAssertEqual(macUITests.components(separatedBy: fixtureKey).count - 1, 0)
        let consumer = try bracedDeclaration(
            in: mobileUITests,
            marker: "func testForegroundResumePreservesMountedMediaOnlyEntry()"
        )
        XCTAssertEqual(consumer.components(separatedBy: fixtureKey).count - 1, 1)
        XCTAssertEqual(
            consumer.components(
                separatedBy:
                    "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX"
            ).count - 1,
            1
        )
        XCTAssertEqual(appModel.components(separatedBy: fixtureUUID).count - 1, 1)
        XCTAssertEqual(mobileUITests.components(separatedBy: fixtureUUID).count - 1, 1)
        XCTAssertEqual(macUITests.components(separatedBy: fixtureUUID).count - 1, 0)
        for collidingFixture in [
            "10000000-0000-4000-8000-000000000001",
            "10000000-0000-4000-8000-000000000002",
            "10000000-0000-4000-8000-000000000003",
            "10000000-0000-4000-8000-000000000004",
            "10000000-0000-4000-8000-000000000005",
            "20000000-0000-4000-8000-",
            "30000000-0000-4000-8000-",
        ] {
            XCTAssertFalse(helper.contains(collidingFixture))
        }

        let mobileLaunch = try bracedDeclaration(
            in: mobileUITests,
            marker: "private func launchApp(additionalEnvironment:"
        )
        let macLaunch = try bracedDeclaration(
            in: macUITests,
            marker: "private func launchIsolatedApp("
        )
        for launchHelper in [mobileLaunch, macLaunch] {
            for required in [
                "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX",
                "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN",
                "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER",
                "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT",
            ] {
                XCTAssertTrue(launchHelper.contains(required))
            }
        }

        let configAndScripts = readableFiles(under: "Config")
            + readableFiles(under: "scripts")
        for readerForm in [
            "$\(fixtureKey)",
            "${\(fixtureKey)}",
            "\(fixtureKey)=",
            "getenv(\"\(fixtureKey)\")",
            "os.environ[\"\(fixtureKey)\"]",
            "ProcessInfo.processInfo.environment[\"\(fixtureKey)\"]",
        ] {
            XCTAssertFalse(
                configAndScripts.contains {
                    $0.text.contains(readerForm)
                },
                "Config/scripts must not read \(fixtureKey) via \(readerForm)"
            )
        }

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(block.contains("UI_TEST_SUPPORT"))
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("UI_TEST_SUPPORT"))
        }
    }

    func testAppModelOnThisDaySeederRequiresDedicatedHostCompilationAndTaskOwnedFixtureContract()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let project = try text("project.yml")
        let mobileUITests = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUITests = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )

        func bracedDeclaration(
            in source: String,
            marker: String
        ) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker))
            let suffix = source[start.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(suffix[...index])
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        func readableFiles(under relativePath: String)
            -> [(path: String, text: String)]
        {
            let root = repositoryRoot.appendingPathComponent(
                relativePath,
                isDirectory: true
            )
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            var files: [(path: String, text: String)] = []
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]
                ).isRegularFile) == true,
                      let contents = try? String(
                        contentsOf: url,
                        encoding: .utf8
                      )
                else { continue }
                let prefix = repositoryRoot.path + "/"
                let path = url.path.hasPrefix(prefix)
                    ? String(url.path.dropFirst(prefix.count))
                    : url.path
                files.append((path, contents))
            }
            return files
        }

        let helperMarker =
            "private func seedUITestOnThisDayEntryIfNeeded() async"
        let helper = try bracedDeclaration(
            in: appModel,
            marker: helperMarker
        )
        let primaryKey = "LOCALJOURNAL_UI_TEST_ON_THIS_DAY"
        let duplicateKey = "LOCALJOURNAL_UI_TEST_ON_THIS_DAY_DUPLICATE"
        let primaryQuoted = "\"\(primaryKey)\""
        let duplicateQuoted = "\"\(duplicateKey)\""
        let primaryUUID = "10000000-0000-4000-8000-000000000003"
        let duplicateUUID = "10000000-0000-4000-8000-000000000004"
        let hostOnlyNeedles = [
            primaryQuoted: 1,
            duplicateQuoted: 1,
            primaryUUID: 1,
            duplicateUUID: 1,
            "versionedState.entry(logicalID:": 2,
            "performRepositoryMutation(": 2,
            "await service.create(": 2,
        ]
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var conditionalStack: [ConditionalFrame] = []
        var actualCounts = Dictionary(
            uniqueKeysWithValues: hostOnlyNeedles.keys.map { ($0, 0) }
        )
        var allFixtureLinesAreHostOnly = true
        for lineSlice in helper.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            for needle in hostOnlyNeedles.keys {
                let occurrences = line.components(
                    separatedBy: needle
                ).count - 1
                guard occurrences > 0 else { continue }
                actualCounts[needle, default: 0] += occurrences
                let uiFrames = conditionalStack.filter(
                    \.isExactUITestSupport
                )
                if !uiFrames.contains(where: \.isActiveBranch)
                    || !uiFrames.allSatisfy(\.isActiveBranch) {
                    allFixtureLinesAreHostOnly = false
                }
            }
        }

        XCTAssertEqual(actualCounts, hostOnlyNeedles)
        XCTAssertTrue(
            allFixtureLinesAreHostOnly
                && helper.hasPrefix(
                    helperMarker + " {\n        #if UI_TEST_SUPPORT"
                ),
            "the entire On This Day fixture must begin inside exact "
                + "active #if UI_TEST_SUPPORT"
        )
        XCTAssertTrue(
            helper.hasSuffix(
                "        #else\n"
                    + "        return\n"
                    + "        #endif\n"
                    + "    }"
            ),
            "On This Day seeder needs exact product return fallback"
        )
        func index(of needle: String) -> String.Index? {
            helper.range(of: needle)?.lowerBound
        }
        let rootFence =
            "guard Self.isIsolatedUITestJournalRoot(store.rootURL) "
                + "else { return }"
        XCTAssertTrue(
            index(of: rootFence).map { rootIndex in
                [
                    index(of: primaryQuoted),
                    index(of: duplicateQuoted),
                    index(of: primaryUUID),
                    index(of: duplicateUUID),
                    index(of: "let calendar = Calendar.current"),
                    index(of: "performRepositoryMutation("),
                ].allSatisfy { candidate in
                    candidate.map { rootIndex < $0 } == true
                }
            } == true,
            "isolated-root guard must precede both quoted key reads, UUIDs, "
                + "date fixture, and mutations"
        )

        XCTAssertEqual(appModel.components(separatedBy: primaryQuoted).count - 1, 1)
        XCTAssertEqual(appModel.components(separatedBy: duplicateQuoted).count - 1, 1)
        XCTAssertEqual(helper.components(separatedBy: primaryQuoted).count - 1, 1)
        XCTAssertEqual(helper.components(separatedBy: duplicateQuoted).count - 1, 1)
        let sourceReaders = readableFiles(under: "Sources").filter {
            $0.text.contains(primaryQuoted) || $0.text.contains(duplicateQuoted)
        }
        XCTAssertEqual(
            Set(sourceReaders.map(\.path)),
            Set(["Sources/LocalJournalApp/AppModel.swift"])
        )

        for excluded in [
            "LOCALJOURNAL_UI_TEST_MEDIA_",
            "LOCALJOURNAL_UI_TEST_FOREGROUND_MEDIA_ONLY",
            "LOCALJOURNAL_UI_TEST_TAG_OVERFLOW",
            "LOCALJOURNAL_UI_TEST_TIMELINE_SCROLL",
            "LOCALJOURNAL_UI_TEST_ROOT_",
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING",
            "LOCALJOURNAL_UI_TEST_PENDING_",
            "LOCALJOURNAL_CLOUDKIT",
            "CloudKit",
            "SQLite",
            "PHPhotoLibrary",
            "mediaLibrary.",
            "requestAuthorization(",
            "performChanges(",
        ] {
            XCTAssertFalse(
                helper.contains(excluded),
                "On This Day fixture captured excluded control/call "
                    + excluded
            )
        }
        for requiredFixture in [
            "let calendar = Calendar.current",
            "let anchor = clock.now()",
            "byAdding: .year,\n            value: -1,",
            "anchor.addingTimeInterval(-365 * 24 * 60 * 60)",
            primaryUUID,
            duplicateUUID,
            "title: \"Prior year menu memory\"",
            "body: \"Opened from the header On This Day menu.\"",
            "dateString: DateFormatting.dayString(from: memoryDate)",
            "title: \"Prior year menu memory second\"",
            "body: \"Opened the exact second same-day memory from Entry Tools.\"",
        ] {
            XCTAssertTrue(
                helper.contains(requiredFixture),
                "On This Day fixture changed: \(requiredFixture)"
            )
        }
        XCTAssertEqual(
            helper.components(separatedBy: "versionedState.entry(logicalID:").count - 1,
            2
        )
        XCTAssertEqual(
            helper.components(separatedBy: "performRepositoryMutation(").count - 1,
            2
        )
        XCTAssertEqual(
            helper.components(separatedBy: "await service.create(").count - 1,
            2
        )
        XCTAssertEqual(
            helper.components(
                separatedBy: "dateString: DateFormatting.dayString(from: memoryDate)"
            ).count - 1,
            2
        )

        let start = try bracedDeclaration(
            in: appModel,
            marker: "func start() async"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "seedUITestOnThisDayEntryIfNeeded()"
            ).count - 1,
            2
        )
        XCTAssertEqual(
            start.components(
                separatedBy: "await seedUITestOnThisDayEntryIfNeeded()"
            ).count - 1,
            1
        )
        var startupCursor = start.startIndex
        for seeder in [
            "await seedUITestMediaFilterEntriesIfNeeded()",
            "await seedUITestForegroundMediaOnlyEntryIfNeeded()",
            "await seedUITestOnThisDayEntryIfNeeded()",
            "await seedUITestTagOverflowEntriesIfNeeded()",
            "await seedUITestTimelineScrollEntriesIfNeeded()",
        ] {
            let range = try XCTUnwrap(
                start.range(
                    of: seeder,
                    range: startupCursor..<start.endIndex
                )
            )
            startupCursor = range.upperBound
        }

        XCTAssertEqual(
            mobileUITests.components(separatedBy: primaryQuoted).count - 1,
            3
        )
        XCTAssertEqual(
            macUITests.components(separatedBy: primaryQuoted).count - 1,
            1
        )
        XCTAssertEqual(
            mobileUITests.components(separatedBy: duplicateQuoted).count - 1,
            1
        )
        XCTAssertEqual(
            macUITests.components(separatedBy: duplicateQuoted).count - 1,
            0
        )
        let duplicateConsumer = try bracedDeclaration(
            in: mobileUITests,
            marker: "func testMobileEntryToolsOnThisDayOpensExactSameDayEntry()"
        )
        let tagKey = "LOCALJOURNAL_UI_TEST_TAG_OVERFLOW"
        let tagQuoted = "\"\(tagKey)\""
        XCTAssertEqual(
            duplicateConsumer.components(separatedBy: primaryQuoted).count - 1,
            1
        )
        XCTAssertEqual(
            duplicateConsumer.components(separatedBy: duplicateQuoted).count - 1,
            1
        )
        XCTAssertEqual(
            duplicateConsumer.components(separatedBy: tagQuoted).count - 1,
            0
        )
        let tagConsumer = try bracedDeclaration(
            in: mobileUITests,
            marker: "func testMobileHeaderMoreTagFilterShowsTaggedEntriesOnly()"
        )
        XCTAssertEqual(tagConsumer.components(separatedBy: tagQuoted).count - 1, 1)
        XCTAssertEqual(
            tagConsumer.components(separatedBy: duplicateQuoted).count - 1,
            0
        )
        let tagHelper = try bracedDeclaration(
            in: appModel,
            marker: "private func seedUITestTagOverflowEntriesIfNeeded() async"
        )
        XCTAssertEqual(helper.components(separatedBy: tagQuoted).count - 1, 0)
        XCTAssertEqual(tagHelper.components(separatedBy: duplicateQuoted).count - 1, 0)

        XCTAssertEqual(appModel.components(separatedBy: primaryUUID).count - 1, 1)
        XCTAssertEqual(appModel.components(separatedBy: duplicateUUID).count - 1, 2)
        XCTAssertEqual(helper.components(separatedBy: primaryUUID).count - 1, 1)
        XCTAssertEqual(helper.components(separatedBy: duplicateUUID).count - 1, 1)
        XCTAssertEqual(tagHelper.components(separatedBy: duplicateUUID).count - 1, 1)
        XCTAssertEqual(mobileUITests.components(separatedBy: primaryUUID).count - 1, 1)
        XCTAssertEqual(mobileUITests.components(separatedBy: duplicateUUID).count - 1, 1)
        XCTAssertEqual(macUITests.components(separatedBy: primaryUUID).count - 1, 0)
        XCTAssertEqual(macUITests.components(separatedBy: duplicateUUID).count - 1, 0)

        let mobileLaunch = try bracedDeclaration(
            in: mobileUITests,
            marker: "private func launchApp(additionalEnvironment:"
        )
        let macLaunch = try bracedDeclaration(
            in: macUITests,
            marker: "private func launchIsolatedApp("
        )
        for launchHelper in [mobileLaunch, macLaunch] {
            for required in [
                "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX",
                "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN",
                "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER",
                "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT",
            ] {
                XCTAssertTrue(launchHelper.contains(required))
            }
        }

        let configAndScripts = readableFiles(under: "Config")
            + readableFiles(under: "scripts")
        for key in [primaryKey, duplicateKey] {
            for readerForm in [
                "$\(key)",
                "${\(key)}",
                "\(key)=",
                "getenv(\"\(key)\")",
                "os.environ[\"\(key)\"]",
                "ProcessInfo.processInfo.environment[\"\(key)\"]",
            ] {
                XCTAssertFalse(
                    configAndScripts.contains {
                        $0.text.contains(readerForm)
                    },
                    "Config/scripts must not read \(key) via \(readerForm)"
                )
            }
        }

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(block.contains("UI_TEST_SUPPORT"))
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("UI_TEST_SUPPORT"))
        }
    }

    func testAppModelTimelineScrollSeederRequiresDedicatedHostCompilationAndTaskOwnedFixtureContract()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let project = try text("project.yml")
        let mobileUITests = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUITests = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )

        func bracedDeclaration(
            in source: String,
            marker: String
        ) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker))
            let suffix = source[start.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(suffix[...index])
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        func readableFiles(under relativePath: String)
            -> [(path: String, text: String)]
        {
            let root = repositoryRoot.appendingPathComponent(
                relativePath,
                isDirectory: true
            )
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            var files: [(path: String, text: String)] = []
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]
                ).isRegularFile) == true,
                      let contents = try? String(
                        contentsOf: url,
                        encoding: .utf8
                      )
                else { continue }
                let prefix = repositoryRoot.path + "/"
                let path = url.path.hasPrefix(prefix)
                    ? String(url.path.dropFirst(prefix.count))
                    : url.path
                files.append((path, contents))
            }
            return files
        }

        let helperMarker =
            "private func seedUITestTimelineScrollEntriesIfNeeded() async"
        let helper = try bracedDeclaration(
            in: appModel,
            marker: helperMarker
        )
        let key = "LOCALJOURNAL_UI_TEST_TIMELINE_SCROLL"
        let quotedKey = "\"\(key)\""
        let keepReadOnlyKey =
            "LOCALJOURNAL_UI_TEST_KEEP_PRODUCTION_ACCESS_READ_ONLY"
        let quotedKeepReadOnlyKey = "\"\(keepReadOnlyKey)\""
        let hostOnlyNeedles = [
            quotedKey: 1,
            "Calendar(identifier: .gregorian)": 1,
            "DateComponents(year: 2026, month: 7, day: 17)": 1,
            "for index in 0..<18": 1,
            "20000000-0000-4000-8000-%012d": 1,
            "versionedState.entry(logicalID: entryID)": 1,
            "byAdding: .day": 1,
            "performRepositoryMutation(": 1,
            "await service.create(": 1,
            "Scroll fixture %02d": 1,
            "Vertical scrolling must win over the row swipe gesture.": 1,
        ]
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var conditionalStack: [ConditionalFrame] = []
        var actualCounts = Dictionary(
            uniqueKeysWithValues: hostOnlyNeedles.keys.map { ($0, 0) }
        )
        var allFixtureLinesAreHostOnly = true
        for lineSlice in helper.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            for needle in hostOnlyNeedles.keys {
                let occurrences = line.components(
                    separatedBy: needle
                ).count - 1
                guard occurrences > 0 else { continue }
                actualCounts[needle, default: 0] += occurrences
                let uiFrames = conditionalStack.filter(
                    \.isExactUITestSupport
                )
                if !uiFrames.contains(where: \.isActiveBranch)
                    || !uiFrames.allSatisfy(\.isActiveBranch) {
                    allFixtureLinesAreHostOnly = false
                }
            }
        }

        XCTAssertEqual(actualCounts, hostOnlyNeedles)
        XCTAssertTrue(
            allFixtureLinesAreHostOnly
                && helper.hasPrefix(
                    helperMarker + " {\n        #if UI_TEST_SUPPORT"
                ),
            "the entire Timeline Scroll fixture must begin inside exact "
                + "active #if UI_TEST_SUPPORT"
        )
        XCTAssertTrue(
            helper.hasSuffix(
                "        #else\n"
                    + "        return\n"
                    + "        #endif\n"
                    + "    }"
            ),
            "Timeline Scroll seeder needs exact product return fallback"
        )
        func index(of needle: String) -> String.Index? {
            helper.range(of: needle)?.lowerBound
        }
        let rootFence =
            "guard Self.isIsolatedUITestJournalRoot(store.rootURL) "
                + "else { return }"
        XCTAssertTrue(
            index(of: rootFence).map { rootIndex in
                [
                    index(of: quotedKey),
                    index(of: "Calendar(identifier: .gregorian)"),
                    index(of: "DateComponents(year: 2026, month: 7, day: 17)"),
                    index(of: "for index in 0..<18"),
                    index(of: "20000000-0000-4000-8000-%012d"),
                    index(of: "versionedState.entry(logicalID: entryID)"),
                    index(of: "byAdding: .day"),
                    index(of: "Scroll fixture %02d"),
                    index(of: "performRepositoryMutation("),
                ].allSatisfy { candidate in
                    candidate.map { rootIndex < $0 } == true
                }
            } == true,
            "isolated-root guard must precede the key, date/loop/ID/content, "
                + "idempotence check, and mutation"
        )

        XCTAssertEqual(appModel.components(separatedBy: quotedKey).count - 1, 1)
        XCTAssertEqual(helper.components(separatedBy: quotedKey).count - 1, 1)
        let sourceReaders = readableFiles(under: "Sources").filter {
            $0.text.contains(quotedKey)
        }
        XCTAssertEqual(
            Set(sourceReaders.map(\.path)),
            Set(["Sources/LocalJournalApp/AppModel.swift"])
        )

        for requiredFixture in [
            "let calendar = Calendar(identifier: .gregorian)",
            "DateComponents(year: 2026, month: 7, day: 17)",
            ") ?? clock.now()",
            "for index in 0..<18",
            "format: \"20000000-0000-4000-8000-%012d\"",
            "index + 1",
            "guard let uuid = UUID(uuidString: rawID) else { continue }",
            "let entryID = EntryID(rawValue: uuid)",
            "guard versionedState.entry(logicalID: entryID) == nil else",
            "byAdding: .day,\n                value: -index,",
            ") ?? baseDate",
            "dateString: DateFormatting.dayString(from: date)",
            "title: String(format: \"Scroll fixture %02d\", index + 1)",
            "body: \"Vertical scrolling must win over the row swipe gesture.\"",
        ] {
            XCTAssertTrue(
                helper.contains(requiredFixture),
                "Timeline Scroll fixture changed: \(requiredFixture)"
            )
        }
        XCTAssertEqual(
            helper.components(
                separatedBy: "versionedState.entry(logicalID: entryID)"
            ).count - 1,
            1
        )
        XCTAssertEqual(
            helper.components(separatedBy: "performRepositoryMutation(").count - 1,
            1
        )
        XCTAssertEqual(
            helper.components(separatedBy: "await service.create(").count - 1,
            1
        )

        for excluded in [
            keepReadOnlyKey,
            "LOCALJOURNAL_UI_TEST_TIMELINE_PLACEHOLDER",
            "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE",
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE",
            "LOCALJOURNAL_UI_TEST_MEDIA_",
            "LOCALJOURNAL_UI_TEST_FOREGROUND_MEDIA_ONLY",
            "LOCALJOURNAL_UI_TEST_ON_THIS_DAY",
            "LOCALJOURNAL_UI_TEST_TAG_OVERFLOW",
            "LOCALJOURNAL_UI_TEST_ROOT_",
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING",
            "LOCALJOURNAL_UI_TEST_PENDING_",
            "LOCALJOURNAL_CLOUDKIT",
            "CloudKit",
            "SQLite",
            "PHPhotoLibrary",
            "mediaLibrary.",
            "requestAuthorization(",
            "performChanges(",
            "FileJournalRepository",
        ] {
            XCTAssertFalse(
                helper.contains(excluded),
                "Timeline Scroll fixture captured excluded control/call "
                    + excluded
            )
        }

        let start = try bracedDeclaration(
            in: appModel,
            marker: "func start() async"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "seedUITestTimelineScrollEntriesIfNeeded()"
            ).count - 1,
            2
        )
        XCTAssertEqual(
            start.components(
                separatedBy: "await seedUITestTimelineScrollEntriesIfNeeded()"
            ).count - 1,
            1
        )
        var startupCursor = start.startIndex
        for seeder in [
            "await seedUITestMediaFilterEntriesIfNeeded()",
            "await seedUITestForegroundMediaOnlyEntryIfNeeded()",
            "await seedUITestOnThisDayEntryIfNeeded()",
            "await seedUITestTagOverflowEntriesIfNeeded()",
            "await seedUITestTimelineScrollEntriesIfNeeded()",
            "seedUITestTimelinePlaceholderIfNeeded()",
            "seedUITestOrphanedTimelineInventoryIfNeeded()",
        ] {
            let range = try XCTUnwrap(
                start.range(
                    of: seeder,
                    range: startupCursor..<start.endIndex
                )
            )
            startupCursor = range.upperBound
        }

        XCTAssertEqual(
            mobileUITests.components(separatedBy: quotedKey).count - 1,
            4
        )
        XCTAssertEqual(
            macUITests.components(separatedBy: quotedKey).count - 1,
            0
        )
        let readOnlyConsumer = try bracedDeclaration(
            in: mobileUITests,
            marker:
                "func testMobileListKeepsTrashSwipeDiscoverableWhileWriterIsReadOnly()"
        )
        let verticalDragConsumer = try bracedDeclaration(
            in: mobileUITests,
            marker:
                "func testMobileListVerticalDragOnEntryScrollsWithoutRevealingTrash()"
        )
        XCTAssertEqual(
            readOnlyConsumer.components(separatedBy: quotedKey).count - 1,
            2
        )
        XCTAssertEqual(
            readOnlyConsumer.components(
                separatedBy: quotedKeepReadOnlyKey
            ).count - 1,
            1
        )
        let writableLaunch =
            "let writableApp = launchApp(additionalEnvironment: [\n"
                + "            \(quotedKey): \"1\"\n"
                + "        ])"
        let readOnlyLaunch =
            "let readOnlyApp = launchApp(additionalEnvironment: [\n"
                + "            \(quotedKey): \"1\",\n"
                + "            \(quotedKeepReadOnlyKey): \"1\",\n"
                + "        ])"
        XCTAssertTrue(readOnlyConsumer.contains(writableLaunch))
        XCTAssertTrue(readOnlyConsumer.contains(readOnlyLaunch))
        let writableLaunchIndex = try XCTUnwrap(
            readOnlyConsumer.range(of: writableLaunch)?.lowerBound
        )
        let writableTerminationIndex = try XCTUnwrap(
            readOnlyConsumer.range(of: "writableApp.terminate()")?.lowerBound
        )
        let readOnlyLaunchIndex = try XCTUnwrap(
            readOnlyConsumer.range(of: readOnlyLaunch)?.lowerBound
        )
        XCTAssertLessThan(writableLaunchIndex, writableTerminationIndex)
        XCTAssertLessThan(writableTerminationIndex, readOnlyLaunchIndex)
        XCTAssertEqual(
            verticalDragConsumer.components(separatedBy: quotedKey).count - 1,
            1
        )
        XCTAssertEqual(
            verticalDragConsumer.components(
                separatedBy: quotedKeepReadOnlyKey
            ).count - 1,
            0
        )
        for required in [
            "Scroll fixture 01",
            "Scroll fixture 07",
            "Scroll fixture 10",
        ] {
            XCTAssertTrue(mobileUITests.contains(required))
        }

        let mobileLaunch = try bracedDeclaration(
            in: mobileUITests,
            marker: "private func launchApp(additionalEnvironment:"
        )
        for required in [
            "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX",
            "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN",
            "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER",
            "LOCALJOURNAL_UI_TEST_EXPOSE_EDITOR_SAVE_STATE",
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT",
        ] {
            XCTAssertTrue(mobileLaunch.contains(required))
        }

        let configAndScripts = readableFiles(under: "Config")
            + readableFiles(under: "scripts")
        for readerForm in [
            "$\(key)",
            "${\(key)}",
            "\(key)=",
            "getenv(\"\(key)\")",
            "os.environ[\"\(key)\"]",
            "ProcessInfo.processInfo.environment[\"\(key)\"]",
        ] {
            XCTAssertFalse(
                configAndScripts.contains { $0.text.contains(readerForm) },
                "Config/scripts must not read \(key) via \(readerForm)"
            )
        }

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(block.contains("UI_TEST_SUPPORT"))
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("UI_TEST_SUPPORT"))
        }
    }

    func testAppModelTimelinePlaceholderSeederRequiresDedicatedHostCompilationAndTaskOwnedFixtureContract()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let project = try text("project.yml")
        let mobileUITests = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUITests = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )

        func bracedDeclaration(
            in source: String,
            marker: String
        ) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker))
            let suffix = source[start.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(suffix[...index])
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        func readableFiles(under relativePath: String)
            -> [(path: String, text: String)]
        {
            let root = repositoryRoot.appendingPathComponent(
                relativePath,
                isDirectory: true
            )
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            var files: [(path: String, text: String)] = []
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]
                ).isRegularFile) == true,
                      let contents = try? String(
                        contentsOf: url,
                        encoding: .utf8
                      )
                else { continue }
                let prefix = repositoryRoot.path + "/"
                let path = url.path.hasPrefix(prefix)
                    ? String(url.path.dropFirst(prefix.count))
                    : url.path
                files.append((path, contents))
            }
            return files
        }

        func quotedLocalJournalKeys(in source: String) -> [String] {
            source.split(
                separator: "\"",
                omittingEmptySubsequences: false
            ).enumerated().compactMap { offset, component in
                guard offset % 2 == 1 else { return nil }
                let candidate = String(component)
                return candidate.hasPrefix("LOCALJOURNAL_")
                    ? candidate
                    : nil
            }
        }

        let helperMarker =
            "private func seedUITestTimelinePlaceholderIfNeeded()"
        let helper = try bracedDeclaration(
            in: appModel,
            marker: helperMarker
        )
        let key = "LOCALJOURNAL_UI_TEST_TIMELINE_PLACEHOLDER"
        let quotedKey = "\"\(key)\""
        let fixtureUUID = "30000000-0000-4000-8000-000000000001"
        let hostOnlyNeedles = [
            quotedKey: 1,
            fixtureUUID: 1,
            "StorageLocator.current(": 1,
            "EntryID(rawValue: rawID)": 1,
            "dateString: \"2026-07-18\"": 1,
            "applyICloudEntryInventory(": 1,
            "ICloudEntryInventorySnapshot(": 1,
            "activeStorageIDs: [locator.storageBasename]": 1,
            "trashedStorageIDs: []": 1,
        ]
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var conditionalStack: [ConditionalFrame] = []
        var actualCounts = Dictionary(
            uniqueKeysWithValues: hostOnlyNeedles.keys.map { ($0, 0) }
        )
        var allFixtureLinesAreHostOnly = true
        for lineSlice in helper.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            for needle in hostOnlyNeedles.keys {
                let occurrences = line.components(
                    separatedBy: needle
                ).count - 1
                guard occurrences > 0 else { continue }
                actualCounts[needle, default: 0] += occurrences
                let uiFrames = conditionalStack.filter(
                    \.isExactUITestSupport
                )
                if !uiFrames.contains(where: \.isActiveBranch)
                    || !uiFrames.allSatisfy(\.isActiveBranch) {
                    allFixtureLinesAreHostOnly = false
                }
            }
        }

        XCTAssertEqual(actualCounts, hostOnlyNeedles)
        XCTAssertTrue(
            allFixtureLinesAreHostOnly
                && helper.hasPrefix(
                    helperMarker + " {\n        #if UI_TEST_SUPPORT"
                ),
            "the entire Timeline Placeholder fixture must begin inside "
                + "exact active #if UI_TEST_SUPPORT"
        )
        XCTAssertTrue(
            helper.hasSuffix(
                "        #else\n"
                    + "        return\n"
                    + "        #endif\n"
                    + "    }"
            ),
            "Timeline Placeholder seeder needs exact product return fallback"
        )
        func index(of needle: String) -> String.Index? {
            helper.range(of: needle)?.lowerBound
        }
        let rootFence =
            "guard Self.isIsolatedUITestJournalRoot(store.rootURL) "
                + "else { return }"
        XCTAssertTrue(
            index(of: rootFence).map { rootIndex in
                [
                    index(of: quotedKey),
                    index(of: fixtureUUID),
                    index(of: "dateString: \"2026-07-18\""),
                    index(of: "StorageLocator.current("),
                    index(of: "EntryID(rawValue: rawID)"),
                    index(of: "applyICloudEntryInventory("),
                    index(of: "ICloudEntryInventorySnapshot("),
                ].allSatisfy { candidate in
                    candidate.map { rootIndex < $0 } == true
                }
            } == true,
            "isolated-root guard must precede the quoted key, UUID/date, "
                + "locator, and inventory publication"
        )

        XCTAssertEqual(appModel.components(separatedBy: quotedKey).count - 1, 1)
        XCTAssertEqual(helper.components(separatedBy: quotedKey).count - 1, 1)
        XCTAssertEqual(quotedLocalJournalKeys(in: helper), [key])
        let sourceReaders = readableFiles(under: "Sources").filter {
            $0.text.contains(quotedKey)
        }
        XCTAssertEqual(
            Set(sourceReaders.map(\.path)),
            Set(["Sources/LocalJournalApp/AppModel.swift"])
        )

        for requiredFixture in [
            "let rawID = UUID(",
            "uuidString: \"\(fixtureUUID)\"",
            "let locator = try? StorageLocator.current(",
            "entryID: EntryID(rawValue: rawID)",
            "dateString: \"2026-07-18\"",
            "applyICloudEntryInventory(",
            "ICloudEntryInventorySnapshot(",
            "activeStorageIDs: [locator.storageBasename]",
            "trashedStorageIDs: []",
        ] {
            XCTAssertTrue(
                helper.contains(requiredFixture),
                "Timeline Placeholder fixture changed: \(requiredFixture)"
            )
        }
        XCTAssertEqual(appModel.components(separatedBy: fixtureUUID).count - 1, 1)
        XCTAssertEqual(helper.components(separatedBy: fixtureUUID).count - 1, 1)
        XCTAssertEqual(
            helper.components(
                separatedBy:
                    "Self.isIsolatedUITestJournalRoot(store.rootURL)"
            ).count - 1,
            1
        )
        for (needle, expectedCount) in [
            ("StorageLocator.current(", 1),
            ("EntryID(rawValue: rawID)", 1),
            ("applyICloudEntryInventory(", 1),
            ("ICloudEntryInventorySnapshot(", 1),
            ("activeStorageIDs: [locator.storageBasename]", 1),
            ("trashedStorageIDs: []", 1),
        ] {
            XCTAssertEqual(
                helper.components(separatedBy: needle).count - 1,
                expectedCount,
                "Timeline Placeholder count changed for \(needle)"
            )
        }

        for excluded in [
            "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE_INVENTORY",
            "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE_INVENTORY_MANUAL_RELEASE",
            "30000000-0000-4000-8000-000000000002",
            "LOCALJOURNAL_UI_TEST_TIMELINE_SCROLL",
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE",
            "LOCALJOURNAL_UI_TEST_MEDIA_",
            "LOCALJOURNAL_UI_TEST_FOREGROUND_MEDIA_ONLY",
            "LOCALJOURNAL_UI_TEST_ON_THIS_DAY",
            "LOCALJOURNAL_UI_TEST_TAG_OVERFLOW",
            "LOCALJOURNAL_UI_TEST_ROOT_",
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING",
            "LOCALJOURNAL_UI_TEST_PENDING_",
            "Task {",
            "scheduler.sleep(",
            "applyTimelineCatalog(",
            "JournalTimelineCatalog(",
            "performRepositoryMutation(",
            "await service.create(",
            "FileJournalRepository",
            "JournalManagedAuthority",
            "CloudKit",
            "SQLite",
            "PHPhotoLibrary",
            "mediaLibrary.",
            "requestAuthorization(",
            "performChanges(",
        ] {
            XCTAssertFalse(
                helper.contains(excluded),
                "Timeline Placeholder captured excluded control/call "
                    + excluded
            )
        }

        let start = try bracedDeclaration(
            in: appModel,
            marker: "func start() async"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "seedUITestTimelinePlaceholderIfNeeded()"
            ).count - 1,
            2
        )
        XCTAssertEqual(
            start.components(
                separatedBy: "seedUITestTimelinePlaceholderIfNeeded()"
            ).count - 1,
            1
        )
        var startupCursor = start.startIndex
        for call in [
            "await seedUITestTimelineScrollEntriesIfNeeded()",
            "seedUITestTimelinePlaceholderIfNeeded()",
            "seedUITestOrphanedTimelineInventoryIfNeeded()",
            "await migrateLegacyVisibleICloudDriveJournalIfNeeded()",
        ] {
            let range = try XCTUnwrap(
                start.range(
                    of: call,
                    range: startupCursor..<start.endIndex
                )
            )
            startupCursor = range.upperBound
        }

        XCTAssertEqual(
            mobileUITests.components(separatedBy: quotedKey).count - 1,
            1
        )
        XCTAssertEqual(
            macUITests.components(separatedBy: quotedKey).count - 1,
            0
        )
        XCTAssertEqual(
            mobileUITests.components(separatedBy: fixtureUUID).count - 1,
            0
        )
        XCTAssertEqual(
            macUITests.components(separatedBy: fixtureUUID).count - 1,
            0
        )
        let consumerName =
            "testTimelinePlaceholderTapDoesNotOpenSyntheticEditor"
        XCTAssertEqual(
            mobileUITests.components(separatedBy: consumerName).count - 1,
            1
        )
        let consumer = try bracedDeclaration(
            in: mobileUITests,
            marker: "func \(consumerName)() throws"
        )
        XCTAssertEqual(consumer.components(separatedBy: quotedKey).count - 1, 1)
        XCTAssertEqual(quotedLocalJournalKeys(in: consumer), [key])
        for (needle, expectedCount) in [
            ("Loading entry…", 1),
            ("mobile-entry-created-time", 1),
            ("Preview", 1),
            ("mobile-browse-content-list", 1),
            ("entry-close-button", 1),
            ("icloud-entry-download-state", 1),
            ("placeholder.press(forDuration: 0.8)", 1),
            ("placeholder.tap()", 1),
        ] {
            XCTAssertEqual(
                consumer.components(separatedBy: needle).count - 1,
                expectedCount,
                "Timeline Placeholder UI assertion changed for \(needle)"
            )
        }

        let configAndScripts = readableFiles(under: "Config")
            + readableFiles(under: "scripts")
        for readerForm in [
            "$\(key)",
            "${\(key)}",
            "\(key)=",
            "getenv(\"\(key)\")",
            "os.environ[\"\(key)\"]",
            "ProcessInfo.processInfo.environment[\"\(key)\"]",
        ] {
            XCTAssertFalse(
                configAndScripts.contains { $0.text.contains(readerForm) },
                "Config/scripts must not read \(key) via \(readerForm)"
            )
        }

        let mobileLaunch = try bracedDeclaration(
            in: mobileUITests,
            marker: "private func launchApp(additionalEnvironment:"
        )
        let macLaunch = try bracedDeclaration(
            in: macUITests,
            marker: "private func launchIsolatedApp("
        )
        for launchHelper in [mobileLaunch, macLaunch] {
            for required in [
                "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX",
                "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN",
                "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER",
                "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT",
            ] {
                XCTAssertTrue(launchHelper.contains(required))
            }
        }
        XCTAssertTrue(
            mobileLaunch.contains(
                "LOCALJOURNAL_UI_TEST_EXPOSE_EDITOR_SAVE_STATE"
            )
        )
        XCTAssertTrue(
            macLaunch.contains("LOCALJOURNAL_UI_TEST_DOCUMENTS_ROOT")
        )

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(block.contains("UI_TEST_SUPPORT"))
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("UI_TEST_SUPPORT"))
        }
    }

    func testAppModelOrphanedTimelineInventoryStateMachineRequiresDedicatedHostCompilationAndCurrentRootSessionContract()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let contentView = try text("Sources/LocalJournalApp/ContentView.swift")
        let project = try text("project.yml")
        let mobileUITests = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUITests = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )

        func bracedDeclaration(
            in source: String,
            marker: String
        ) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker))
            let suffix = source[start.lowerBound...]
            let opening = try XCTUnwrap(suffix.firstIndex(of: "{"))
            var depth = 0
            var index = opening
            while index < suffix.endIndex {
                switch suffix[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(suffix[...index])
                    }
                default:
                    break
                }
                index = suffix.index(after: index)
            }
            XCTFail("unterminated declaration: \(marker)")
            return ""
        }

        func readableFiles(under relativePath: String)
            -> [(path: String, text: String)]
        {
            let root = repositoryRoot.appendingPathComponent(
                relativePath,
                isDirectory: true
            )
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            var files: [(path: String, text: String)] = []
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]
                ).isRegularFile) == true,
                      let contents = try? String(
                        contentsOf: url,
                        encoding: .utf8
                      )
                else { continue }
                let prefix = repositoryRoot.path + "/"
                let path = url.path.hasPrefix(prefix)
                    ? String(url.path.dropFirst(prefix.count))
                    : url.path
                files.append((path, contents))
            }
            return files
        }

        func quotedLocalJournalKeys(in source: String) -> [String] {
            source.split(
                separator: "\"",
                omittingEmptySubsequences: false
            ).enumerated().compactMap { offset, component in
                guard offset % 2 == 1 else { return nil }
                let candidate = String(component)
                return candidate.hasPrefix("LOCALJOURNAL_")
                    ? candidate
                    : nil
            }
        }

        func containsOrdered(_ needles: [String], in source: String) -> Bool {
            var cursor = source.startIndex
            for needle in needles {
                guard let range = source.range(
                    of: needle,
                    range: cursor..<source.endIndex
                ) else { return false }
                cursor = range.upperBound
            }
            return true
        }

        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        func exactHostOnlyCoverage(
            of needles: [String],
            in source: String
        ) -> Bool {
            var stack: [ConditionalFrame] = []
            var counts = Dictionary(
                uniqueKeysWithValues: needles.map { ($0, 0) }
            )
            var allCovered = true
            for lineSlice in source.split(
                separator: "\n",
                omittingEmptySubsequences: false
            ) {
                let line = String(lineSlice)
                let trimmed = line.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                if trimmed.hasPrefix("#if ") {
                    stack.append(
                        ConditionalFrame(
                            isExactUITestSupport:
                                trimmed == "#if UI_TEST_SUPPORT",
                            isActiveBranch: true
                        )
                    )
                    continue
                }
                if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                    if !stack.isEmpty {
                        stack[stack.count - 1].isActiveBranch = false
                    }
                    continue
                }
                if trimmed == "#endif" {
                    if !stack.isEmpty { stack.removeLast() }
                    continue
                }
                for needle in needles {
                    let occurrences = line.components(
                        separatedBy: needle
                    ).count - 1
                    guard occurrences > 0 else { continue }
                    counts[needle, default: 0] += occurrences
                    let uiFrames = stack.filter(\.isExactUITestSupport)
                    if !uiFrames.contains(where: \.isActiveBranch)
                        || !uiFrames.allSatisfy(\.isActiveBranch) {
                        allCovered = false
                    }
                }
            }
            return allCovered && needles.allSatisfy {
                counts[$0, default: 0] > 0
            }
        }

        let helperMarker =
            "private func seedUITestOrphanedTimelineInventoryIfNeeded()"
        let helper = try bracedDeclaration(
            in: appModel,
            marker: helperMarker
        )
        let exposure = try bracedDeclaration(
            in: appModel,
            marker:
                "var shouldExposeUITestOrphanedTimelineInventoryInjection: Bool"
        )
        let inject = try bracedDeclaration(
            in: appModel,
            marker: "func injectUITestOrphanedTimelineInventory()"
        )
        let release = try bracedDeclaration(
            in: appModel,
            marker: "func releaseUITestOrphanedTimelineInventory()"
        )
        let clearRootState = try bracedDeclaration(
            in: appModel,
            marker: "private func clearAppliedJournalRootState()"
        )
        let closeRootSession = try bracedDeclaration(
            in: appModel,
            marker:
                "private func closeJournalSession(reason: JournalRootCloseReason) async"
        )
        let applyPreparedRoot = try bracedDeclaration(
            in: appModel,
            marker: "private func applyPreparedJournalRoot("
        )
        let overlay = try bracedDeclaration(
            in: contentView,
            marker: ".overlay(alignment: .topLeading)"
        )

        let primaryKey =
            "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE_INVENTORY"
        let manualKey =
            "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE_INVENTORY_MANUAL_RELEASE"
        let primaryQuoted = "\"\(primaryKey)\""
        let manualQuoted = "\"\(manualKey)\""
        let fixtureUUID = "30000000-0000-4000-8000-000000000002"
        let hostOnlyNeedles = [
            primaryQuoted: 1,
            manualQuoted: 1,
            fixtureUUID: 1,
            "StorageLocator.current(": 1,
            "EntryID(rawValue: rawID)": 1,
            "dateString: \"2026-07-08\"": 1,
            "applyICloudEntryInventory(": 1,
            "Task { @MainActor [weak self] in": 1,
            "scheduler.sleep(nanoseconds: 8_000_000_000)": 1,
            "applyTimelineCatalog(": 1,
        ]
        var conditionalStack: [ConditionalFrame] = []
        var actualCounts = Dictionary(
            uniqueKeysWithValues: hostOnlyNeedles.keys.map { ($0, 0) }
        )
        var allHelperLinesAreHostOnly = true
        for lineSlice in helper.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                conditionalStack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !conditionalStack.isEmpty {
                    conditionalStack[
                        conditionalStack.count - 1
                    ].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !conditionalStack.isEmpty {
                    conditionalStack.removeLast()
                }
                continue
            }
            for needle in hostOnlyNeedles.keys {
                let occurrences = line.components(
                    separatedBy: needle
                ).count - 1
                guard occurrences > 0 else { continue }
                actualCounts[needle, default: 0] += occurrences
                let uiFrames = conditionalStack.filter(
                    \.isExactUITestSupport
                )
                if !uiFrames.contains(where: \.isActiveBranch)
                    || !uiFrames.allSatisfy(\.isActiveBranch) {
                    allHelperLinesAreHostOnly = false
                }
            }
        }

        XCTAssertEqual(actualCounts, hostOnlyNeedles)
        XCTAssertTrue(
            allHelperLinesAreHostOnly
                && helper.hasPrefix(
                    helperMarker + " {\n        #if UI_TEST_SUPPORT"
                ),
            "[orphan-gap-1] the entire Orphaned Timeline helper must begin "
                + "inside exact active #if UI_TEST_SUPPORT"
        )
        XCTAssertTrue(
            helper.hasSuffix(
                "        #else\n"
                    + "        return\n"
                    + "        #endif\n"
                    + "    }"
            ),
            "[orphan-gap-2] Orphaned Timeline helper needs exact product "
                + "return fallback"
        )
        func helperIndex(of needle: String) -> String.Index? {
            helper.range(of: needle)?.lowerBound
        }
        let helperRootFence =
            "guard Self.isIsolatedUITestJournalRoot(store.rootURL) "
                + "else { return }"
        XCTAssertTrue(
            helperIndex(of: helperRootFence).map { rootIndex in
                [
                    helperIndex(of: primaryQuoted),
                    helperIndex(of: manualQuoted),
                    helperIndex(of: fixtureUUID),
                    helperIndex(of: "dateString: \"2026-07-08\""),
                    helperIndex(of: "StorageLocator.current("),
                    helperIndex(of: "applyICloudEntryInventory("),
                    helperIndex(of: "Task { @MainActor [weak self] in"),
                    helperIndex(of: "applyTimelineCatalog("),
                ].allSatisfy { candidate in
                    candidate.map { rootIndex < $0 } == true
                }
            } == true,
            "[orphan-gap-3] isolated-root guard must precede both keys, "
                + "UUID/date/locator, inventory publication, and delayed task"
        )

        XCTAssertEqual(
            appModel.components(separatedBy: primaryQuoted).count - 1,
            2
        )
        XCTAssertEqual(
            appModel.components(separatedBy: manualQuoted).count - 1,
            2
        )
        XCTAssertEqual(helper.components(separatedBy: primaryQuoted).count - 1, 1)
        XCTAssertEqual(helper.components(separatedBy: manualQuoted).count - 1, 1)
        XCTAssertEqual(exposure.components(separatedBy: primaryQuoted).count - 1, 1)
        XCTAssertEqual(exposure.components(separatedBy: manualQuoted).count - 1, 1)
        XCTAssertEqual(
            quotedLocalJournalKeys(in: helper),
            [primaryKey, manualKey]
        )
        XCTAssertEqual(
            quotedLocalJournalKeys(in: exposure),
            [primaryKey, manualKey]
        )
        for quotedKey in [primaryQuoted, manualQuoted] {
            let sourceReaders = readableFiles(under: "Sources").filter {
                $0.text.contains(quotedKey)
            }
            XCTAssertEqual(
                Set(sourceReaders.map(\.path)),
                Set(["Sources/LocalJournalApp/AppModel.swift"])
            )
        }

        for requiredFixture in [
            "let rawID = UUID(",
            "uuidString: \"\(fixtureUUID)\"",
            "let locator = try? StorageLocator.current(",
            "entryID: EntryID(rawValue: rawID)",
            "dateString: \"2026-07-08\"",
            "applyICloudEntryInventory(",
            "ICloudEntryInventorySnapshot(",
            "activeStorageIDs: [locator.storageBasename]",
            "trashedStorageIDs: []",
            "Task { @MainActor [weak self] in",
            "guard let self else { return }",
            "scheduler.sleep(nanoseconds: 8_000_000_000)",
            "guard !Task.isCancelled else { return }",
            "self.applyTimelineCatalog(",
            "JournalTimelineCatalog(",
            "generatedAt: self.clock.now()",
            "active: []",
            "trash: []",
        ] {
            XCTAssertTrue(
                helper.contains(requiredFixture),
                "Orphaned Timeline automatic fixture changed: \(requiredFixture)"
            )
        }
        XCTAssertEqual(appModel.components(separatedBy: fixtureUUID).count - 1, 2)
        XCTAssertEqual(helper.components(separatedBy: fixtureUUID).count - 1, 1)
        XCTAssertEqual(inject.components(separatedBy: fixtureUUID).count - 1, 1)
        for (needle, expectedCount) in [
            ("StorageLocator.current(", 1),
            ("EntryID(rawValue: rawID)", 1),
            ("applyICloudEntryInventory(", 1),
            ("ICloudEntryInventorySnapshot(", 1),
            ("activeStorageIDs: [locator.storageBasename]", 1),
            ("trashedStorageIDs: []", 1),
            ("Task { @MainActor [weak self] in", 1),
            ("scheduler.sleep(nanoseconds: 8_000_000_000)", 1),
            ("guard !Task.isCancelled else { return }", 1),
            ("applyTimelineCatalog(", 1),
            ("JournalTimelineCatalog(", 1),
            ("generatedAt: self.clock.now()", 1),
        ] {
            XCTAssertEqual(
                helper.components(separatedBy: needle).count - 1,
                expectedCount,
                "Orphaned Timeline automatic count changed for \(needle)"
            )
        }

        let taskBinding =
            "uiTestOrphanedTimelineInventoryTask"
        let sessionBinding =
            "uiTestOrphanedTimelineInventorySession"
        let repositoryRootBinding =
            "uiTestOrphanedTimelineInventoryRepositoryRootID"
        let resetMethod =
            "resetUITestOrphanedTimelineInventoryState"
        let exposureRootFence =
            "guard Self.isIsolatedUITestJournalRoot(store.rootURL) "
                + "else { return false }"
        XCTAssertTrue(
            containsOrdered(
                [
                    exposureRootFence,
                    "let expectedSession = "
                        + "rootCoordinator.snapshot().currentSession",
                    "rootCoordinator.isCurrent(expectedSession)",
                    "let expectedRepositoryRootID = journalRepositoryRootID",
                    primaryQuoted,
                    manualQuoted,
                    "\(sessionBinding) == nil",
                    "\(repositoryRootBinding) == nil",
                    "\(taskBinding) == nil",
                    "!isUITestOrphanedTimelineInventoryWaiting",
                ],
                in: exposure
            ),
            "[orphan-gap-4] manual exposure must bind the isolated current "
                + "repository session before reading either key or pending state"
        )

        let resetImplementation =
            "private func \(resetMethod)() {\n"
                + "        \(taskBinding)?.cancel()\n"
                + "        \(taskBinding) = nil\n"
                + "        \(sessionBinding) = nil\n"
                + "        \(repositoryRootBinding) = nil\n"
                + "        isUITestOrphanedTimelineInventoryWaiting = false\n"
                + "    }"
        let automaticPathIsOwnedAndSessionBound = appModel.contains(
            "private var \(taskBinding): Task<Void, Never>?"
        )
            && appModel.contains(
                "private var \(sessionBinding): JournalRootSessionIdentity?"
            )
            && appModel.contains(
                "private var \(repositoryRootBinding): JournalRootID?"
            )
            && appModel.contains(resetImplementation)
            && exactHostOnlyCoverage(
                of: [
                    taskBinding,
                    sessionBinding,
                    repositoryRootBinding,
                    "func \(resetMethod)()",
                ],
                in: appModel
            )
            && containsOrdered(
                [
                    "let expectedSession = "
                        + "rootCoordinator.snapshot().currentSession",
                    "rootCoordinator.isCurrent(expectedSession)",
                    "let expectedRepositoryRootID = journalRepositoryRootID",
                    manualQuoted,
                    "return",
                    "\(resetMethod)()",
                    "\(sessionBinding) = expectedSession",
                    "\(repositoryRootBinding) = expectedRepositoryRootID",
                    "applyICloudEntryInventory(",
                    "\(taskBinding) = Task { @MainActor [weak self] in",
                    "scheduler.sleep(nanoseconds: 8_000_000_000)",
                    "guard !Task.isCancelled else { return }",
                    "guard let self else { return }",
                    "self.\(sessionBinding) == expectedSession",
                    "self.rootCoordinator.isCurrent(expectedSession)",
                    "self.\(repositoryRootBinding) == expectedRepositoryRootID",
                    "self.journalRepositoryRootID == expectedRepositoryRootID",
                    "Self.isIsolatedUITestJournalRoot(self.store.rootURL)",
                    "self.\(resetMethod)()",
                    "self.applyTimelineCatalog(",
                ],
                in: helper
            )
            && clearRootState.contains("\(resetMethod)()")
            && applyPreparedRoot.contains("\(resetMethod)()")
        XCTAssertTrue(
            automaticPathIsOwnedAndSessionBound,
            "[orphan-gap-5] automatic delayed release must capture the exact "
                + "session and repository root in one owned cancellable task, "
                + "revalidate after suspension, and reset on every lifecycle exit"
        )

        for requiredManualFixture in [
            "guard shouldExposeUITestOrphanedTimelineInventoryInjection",
            "uuidString: \"\(fixtureUUID)\"",
            "dateString: \"2026-07-08\"",
            "isUITestOrphanedTimelineInventoryWaiting = true",
            "applyICloudEntryInventory(",
            "activeStorageIDs: [locator.storageBasename]",
            "trashedStorageIDs: []",
        ] {
            XCTAssertTrue(
                inject.contains(requiredManualFixture),
                "Orphaned Timeline inject path changed: \(requiredManualFixture)"
            )
        }
        for requiredRelease in [
            "applyTimelineCatalog(",
            "JournalTimelineCatalog(",
            "generatedAt: clock.now()",
            "active: []",
            "trash: []",
        ] {
            XCTAssertTrue(
                release.contains(requiredRelease),
                "Orphaned Timeline release path changed: \(requiredRelease)"
            )
        }
        XCTAssertEqual(inject.components(separatedBy: "applyICloudEntryInventory(").count - 1, 1)
        XCTAssertEqual(release.components(separatedBy: "applyTimelineCatalog(").count - 1, 1)

        let manualPathsRevalidateBeforePublishing = containsOrdered(
                [
                    "guard shouldExposeUITestOrphanedTimelineInventoryInjection",
                    "let expectedSession = "
                        + "rootCoordinator.snapshot().currentSession",
                    "rootCoordinator.isCurrent(expectedSession)",
                    "let expectedRepositoryRootID = journalRepositoryRootID",
                    "Self.isIsolatedUITestJournalRoot(store.rootURL)",
                    "else { return }",
                    "\(resetMethod)()",
                    "\(sessionBinding) = expectedSession",
                    "\(repositoryRootBinding) = expectedRepositoryRootID",
                    "isUITestOrphanedTimelineInventoryWaiting = true",
                    "applyICloudEntryInventory(",
                ],
                in: inject
            )
            && containsOrdered(
                [
                    "guard isUITestOrphanedTimelineInventoryWaiting",
                    "let expectedSession = \(sessionBinding)",
                    "let expectedRepositoryRootID = \(repositoryRootBinding)",
                    "else {",
                    "\(resetMethod)()",
                    "return",
                    "}",
                    "\(resetMethod)()",
                    "rootCoordinator.isCurrent(expectedSession)",
                    "journalRepositoryRootID == expectedRepositoryRootID",
                    "Self.isIsolatedUITestJournalRoot(store.rootURL)",
                    "else { return }",
                    "applyTimelineCatalog(",
                ],
                in: release
            )
        XCTAssertTrue(
            manualPathsRevalidateBeforePublishing,
            "[orphan-gap-6] inject and release must recapture, bind, reset, "
                + "and revalidate both identities before either publication"
        )

        XCTAssertTrue(
            exactHostOnlyCoverage(
                of: [
                    "isUITestOrphanedTimelineInventoryWaiting",
                    "shouldExposeUITestOrphanedTimelineInventoryInjection",
                    "func injectUITestOrphanedTimelineInventory()",
                    "func releaseUITestOrphanedTimelineInventory()",
                ],
                in: appModel
            )
        )
        XCTAssertTrue(
            contentView.contains(
                "#if UI_TEST_SUPPORT\n"
                    + "        .overlay(alignment: .topLeading) {"
            )
        )
        for (needle, expectedCount) in [
            ("model.isUITestOrphanedTimelineInventoryWaiting", 1),
            ("model.releaseUITestOrphanedTimelineInventory()", 1),
            ("ui-test-release-orphaned-timeline-inventory", 1),
            ("model.shouldExposeUITestOrphanedTimelineInventoryInjection", 1),
            ("model.injectUITestOrphanedTimelineInventory()", 1),
            ("ui-test-inject-orphaned-timeline-inventory", 1),
        ] {
            XCTAssertEqual(
                overlay.components(separatedBy: needle).count - 1,
                expectedCount,
                "Orphaned Timeline overlay changed for \(needle)"
            )
        }

        XCTAssertTrue(
            closeRootSession.contains("clearAppliedJournalRootState()")
        )
        for lifecycleNeedle in [
            "journalRepositoryRootID = nil",
            "timelineCatalogEntriesByStorageID = [:]",
            "timelineInventoryEntriesByStorageID = [:]",
            "timelineCatalogPendingStorageIDs = []",
            "iCloudActiveInventoryStorageIDs = []",
            "iCloudTrashInventoryStorageIDs = []",
        ] {
            XCTAssertTrue(clearRootState.contains(lifecycleNeedle))
        }
        for transitionNeedle in [
            "rootCoordinator.isCurrent(rootSession)",
            "journalRepositoryRootID = prepared.repositoryRootID",
            "timelineCatalogEntriesByStorageID = [:]",
            "timelineInventoryEntriesByStorageID = [:]",
            "timelineCatalogPendingStorageIDs = []",
            "iCloudActiveInventoryStorageIDs = []",
            "iCloudTrashInventoryStorageIDs = []",
        ] {
            XCTAssertTrue(applyPreparedRoot.contains(transitionNeedle))
        }

        let completeUnit = [helper, exposure, inject, release].joined(
            separator: "\n"
        )
        for excluded in [
            "LOCALJOURNAL_UI_TEST_TIMELINE_PLACEHOLDER",
            "30000000-0000-4000-8000-000000000001",
            "LOCALJOURNAL_UI_TEST_TIMELINE_SCROLL",
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE",
            "LOCALJOURNAL_UI_TEST_MEDIA_",
            "LOCALJOURNAL_UI_TEST_FOREGROUND_MEDIA_ONLY",
            "LOCALJOURNAL_UI_TEST_ON_THIS_DAY",
            "LOCALJOURNAL_UI_TEST_TAG_OVERFLOW",
            "LOCALJOURNAL_UI_TEST_ROOT_",
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING",
            "LOCALJOURNAL_UI_TEST_PENDING_",
            "performRepositoryMutation(",
            "await service.create(",
            "FileJournalRepository",
            "JournalManagedAuthority",
            "CloudKit",
            "SQLite",
            "PHPhotoLibrary",
            "mediaLibrary.",
            "requestAuthorization(",
            "performChanges(",
        ] {
            XCTAssertFalse(
                completeUnit.contains(excluded),
                "Orphaned Timeline state machine captured excluded control/call "
                    + excluded
            )
        }

        let start = try bracedDeclaration(
            in: appModel,
            marker: "func start() async"
        )
        XCTAssertEqual(
            appModel.components(
                separatedBy: "seedUITestOrphanedTimelineInventoryIfNeeded()"
            ).count - 1,
            2
        )
        XCTAssertEqual(
            start.components(
                separatedBy: "seedUITestOrphanedTimelineInventoryIfNeeded()"
            ).count - 1,
            1
        )
        XCTAssertTrue(
            containsOrdered(
                [
                    "await seedUITestTimelineScrollEntriesIfNeeded()",
                    "seedUITestTimelinePlaceholderIfNeeded()",
                    "seedUITestOrphanedTimelineInventoryIfNeeded()",
                    "await migrateLegacyVisibleICloudDriveJournalIfNeeded()",
                ],
                in: start
            )
        )

        XCTAssertEqual(
            mobileUITests.components(separatedBy: primaryQuoted).count - 1,
            1
        )
        XCTAssertEqual(
            mobileUITests.components(separatedBy: manualQuoted).count - 1,
            1
        )
        XCTAssertEqual(
            macUITests.components(separatedBy: primaryQuoted).count - 1,
            0
        )
        XCTAssertEqual(
            macUITests.components(separatedBy: manualQuoted).count - 1,
            0
        )
        XCTAssertEqual(
            mobileUITests.components(separatedBy: fixtureUUID).count - 1,
            0
        )
        XCTAssertEqual(
            macUITests.components(separatedBy: fixtureUUID).count - 1,
            0
        )
        let consumerName =
            "testAuthoritativeCatalogSuppressesOrphanedInventoryPlaceholder"
        XCTAssertEqual(
            mobileUITests.components(separatedBy: consumerName).count - 1,
            1
        )
        let consumer = try bracedDeclaration(
            in: mobileUITests,
            marker: "func \(consumerName)() throws"
        )
        XCTAssertEqual(
            quotedLocalJournalKeys(in: consumer),
            [primaryKey, manualKey]
        )
        for (needle, expectedCount) in [
            ("ui-test-inject-orphaned-timeline-inventory", 1),
            ("inject.tap()", 1),
            ("Loading entry…", 1),
            ("ui-test-release-orphaned-timeline-inventory", 1),
            ("release.tap()", 1),
            ("placeholder.waitForNonExistence(timeout: 8)", 1),
            ("mobile-browse-content-list", 1),
            ("icloud-entry-download-state", 1),
        ] {
            XCTAssertEqual(
                consumer.components(separatedBy: needle).count - 1,
                expectedCount,
                "Orphaned Timeline UI assertion changed for \(needle)"
            )
        }

        let configAndScripts = readableFiles(under: "Config")
            + readableFiles(under: "scripts")
        for key in [primaryKey, manualKey] {
            for readerForm in [
                "$\(key)",
                "${\(key)}",
                "\(key)=",
                "getenv(\"\(key)\")",
                "os.environ[\"\(key)\"]",
                "ProcessInfo.processInfo.environment[\"\(key)\"]",
            ] {
                XCTAssertFalse(
                    configAndScripts.contains {
                        $0.text.contains(readerForm)
                    },
                    "Config/scripts must not read \(key) via \(readerForm)"
                )
            }
        }

        let mobileLaunch = try bracedDeclaration(
            in: mobileUITests,
            marker: "private func launchApp(additionalEnvironment:"
        )
        let macLaunch = try bracedDeclaration(
            in: macUITests,
            marker: "private func launchIsolatedApp("
        )
        for launchHelper in [mobileLaunch, macLaunch] {
            for required in [
                "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX",
                "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN",
                "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER",
                "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT",
            ] {
                XCTAssertTrue(launchHelper.contains(required))
            }
        }
        XCTAssertTrue(
            mobileLaunch.contains(
                "LOCALJOURNAL_UI_TEST_EXPOSE_EDITOR_SAVE_STATE"
            )
        )
        XCTAssertTrue(
            macLaunch.contains("LOCALJOURNAL_UI_TEST_DOCUMENTS_ROOT")
        )

        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: host, in: project)
            )
            XCTAssertTrue(block.contains("UI_TEST_SUPPORT"))
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            let block = try XCTUnwrap(
                projectTargetBlock(named: product, in: project)
            )
            XCTAssertFalse(block.contains("UI_TEST_SUPPORT"))
        }
    }

    func testShippingSourcesDoNotActivatePhase8Through11Implementations() throws {
        let sources = try shippingSources()
        let violations =
            ShippingActivationBoundaryDetector.violations(in: sources)

        XCTAssertGreaterThan(
            sources.filter {
                $0.relativePath.hasPrefix("Sources/LocalJournalApp/")
            }.count,
            0
        )
        XCTAssertGreaterThan(
            sources.filter {
                $0.relativePath.hasPrefix("Sources/LocalJournalOfficial/")
            }.count,
            0
        )
        XCTAssertEqual(
            violations,
            [],
            violations.map(\.description).joined(separator: "\n")
        )
    }

    func testDetectorRejectsSyntheticViolationsInsideAndOutsideAllowlists()
        throws
    {
        let officialLinkPath =
            "Sources/LocalJournalOfficial/OfficialCloudKitFoundationLink.swift"
        let officialLink = try text(officialLinkPath)
            + "\nlet forbiddenReplacement = "
            + "JournalManagedReplacementCompositionPolicy()\n"
        let sources = [
            ShippingActivationBoundaryDetector.SourceFile(
                relativePath: "Sources/LocalJournalApp/Synthetic.swift",
                contents:
                    "let forbiddenMedia = "
                    + "JournalManagedMediaBlobStore(rootURL: root)\n"
                    + "let forbiddenShadow = "
                    + "CloudKitProductionQAShadowGuard.authorize(preflight)\n"
                    + "let forbiddenAudit = "
                    + "CloudKitDevelopmentAuditCommand.execute()\n"
            ),
            ShippingActivationBoundaryDetector.SourceFile(
                relativePath: officialLinkPath,
                contents: officialLink
            ),
        ]

        let violations =
            ShippingActivationBoundaryDetector.violations(in: sources)

        XCTAssertEqual(
            Set(violations.map(\.symbol)),
            [
                "CloudKitProductionQAShadowGuard",
                "CloudKitDevelopmentAuditCommand.execute(",
                "JournalManagedMediaBlobStore",
                "JournalManagedReplacementCompositionPolicy",
            ]
        )
        XCTAssertEqual(violations.count, 4)
    }

    func testAppModelFirstInstallMediaFixtureRequiresDedicatedHostCompilationAndTaskOwnedRootContract() throws {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let mobileUI = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUI = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )

        func count(_ needle: String, in source: String) -> Int {
            source.components(separatedBy: needle).count - 1
        }

        func ordered(_ needles: [String], in source: String) -> Bool {
            var lower = source.startIndex
            for needle in needles {
                guard let range = source.range(
                    of: needle,
                    range: lower..<source.endIndex
                ) else { return false }
                lower = range.upperBound
            }
            return true
        }

        func bracedDeclaration(
            in source: String,
            marker: String
        ) -> String {
            guard let markerRange = source.range(of: marker),
                  let open = source[
                    markerRange.lowerBound...
                  ].firstIndex(of: "{") else { return "" }
            var depth = 0
            var index = open
            while index < source.endIndex {
                switch source[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(source[markerRange.lowerBound...index])
                    }
                default:
                    break
                }
                index = source.index(after: index)
            }
            return ""
        }

        let propertyMarker =
            "private var usesUITestFirstInstallMediaFixture: Bool"
        let property = bracedDeclaration(
            in: appModel,
            marker: propertyMarker
        )
        let readableMarker =
            "private func readableMediaRefsIfAvailable("
        let readable = bracedDeclaration(
            in: appModel,
            marker: readableMarker
        )
        let refresh = bracedDeclaration(
            in: appModel,
            marker: "private func refreshMediaInBackgroundIfNeeded("
        )
        let observation = bracedDeclaration(
            in: appModel,
            marker: "private func startPhotoLibraryChangeObservationIfNeeded()"
        )
        let firstInstallKey =
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_MEDIA"
        let photoChangeKey =
            "LOCALJOURNAL_UI_TEST_PHOTO_CHANGE_MEDIA"
        let quotedFirstInstallKey = "\"\(firstInstallKey)\""
        let quotedPhotoChangeKey = "\"\(photoChangeKey)\""
        let expectedProperty = """
        private var usesUITestFirstInstallMediaFixture: Bool {
                #if UI_TEST_SUPPORT
                guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
                    return false
                }
                return ProcessInfo.processInfo.environment[
                    "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_MEDIA"
                ] == "1"
                #else
                return false
                #endif
            }
        """

        var gaps: [String] = []
        if property != expectedProperty
            || property.contains("DEBUG")
            || property.contains("LOCALJOURNAL_LOCAL_BUILD")
            || count(quotedFirstInstallKey, in: property) != 1
        {
            gaps.append(
                "[first-install-media-gap-1] fixture predicate must be exact "
                    + "UI_TEST_SUPPORT, isolated-root-bound, and false in products"
            )
        }

        let disablePhotoKitKey =
            "\"LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT\""
        let disablePhotoKitFence =
            "#if UI_TEST_SUPPORT || "
                + "LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT"
        let syntheticPrefix: String
        let disablePhotoKitBlock: String
        let realFallbackSuffix: String
        if let fenceRange = readable.range(of: disablePhotoKitFence),
           let endRange = readable.range(
               of: "#endif",
               range: fenceRange.upperBound..<readable.endIndex
           )
        {
            syntheticPrefix = String(readable[..<fenceRange.lowerBound])
            disablePhotoKitBlock = String(
                readable[fenceRange.lowerBound..<endRange.upperBound]
            )
            realFallbackSuffix = String(readable[endRange.upperBound...])
        } else {
            syntheticPrefix = readable
            disablePhotoKitBlock = ""
            realFallbackSuffix = ""
            gaps.append(
                "[first-install-media-gap-2] dedicated PhotoKit-disable block "
                    + "or real fallback disappeared"
            )
        }

        let syntheticBlock = bracedDeclaration(
            in: syntheticPrefix,
            marker: "if usesUITestFirstInstallMediaFixture"
        )
        let lateMediaBlock = bracedDeclaration(
            in: syntheticBlock,
            marker: "if ProcessInfo.processInfo.environment["
        )

        let syntheticNeedles = [
            "if usesUITestFirstInstallMediaFixture {",
            "permissionState = .authorized",
            "globalKey: \"ui-test:first-install-day-media\"",
            ".addingTimeInterval(12 * 60 * 60)",
            "mediaType: .photo",
            "filename: \"first-install-day-media.heic\"",
            "pixelWidth: 3024",
            "pixelHeight: 4032",
            "availabilityStatus: .unavailable",
            "availabilityDetail: \"First-install media fixture\"",
            quotedPhotoChangeKey,
            "] == \"1\", lastObservedPhotoLibraryChangeSequence > 0",
            "lastObservedPhotoLibraryChangeSequence > 0",
            "globalKey: \"ui-test:first-install-day-media-late\"",
            ".addingTimeInterval(13 * 60 * 60)",
            "filename: \"first-install-day-media-late.heic\"",
            "pixelWidth: 4032",
            "pixelHeight: 3024",
            "availabilityDetail: \"Photo change fixture\"",
            "return refs",
        ]
        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        var stack: [ConditionalFrame] = []
        var syntheticCounts = Dictionary(
            uniqueKeysWithValues: syntheticNeedles.map { ($0, 0) }
        )
        var everySyntheticNeedleIsExactHostOnly = true
        for lineSlice in syntheticPrefix.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                stack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !stack.isEmpty {
                    stack[stack.count - 1].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !stack.isEmpty {
                    stack.removeLast()
                }
                continue
            }
            for needle in syntheticNeedles {
                let occurrences = count(needle, in: line)
                guard occurrences > 0 else { continue }
                syntheticCounts[needle, default: 0] += occurrences
                let exactFrames = stack.filter(\.isExactUITestSupport)
                if exactFrames.isEmpty
                    || !exactFrames.allSatisfy(\.isActiveBranch)
                {
                    everySyntheticNeedleIsExactHostOnly = false
                }
            }
        }
        let expectedSyntheticCounts = Dictionary(
            uniqueKeysWithValues: syntheticNeedles.map { needle in
                switch needle {
                case "mediaType: .photo", "availabilityStatus: .unavailable":
                    return (needle, 2)
                default:
                    return (needle, 1)
                }
            }
        )
        let fixtureReturn = syntheticPrefix.range(
            of: "            return refs\n        }"
        )
        let exactCloseAfterFixture = fixtureReturn.flatMap { returnRange in
            syntheticPrefix.range(
                of: "        #endif",
                range: returnRange.upperBound..<syntheticPrefix.endIndex
            )
        }
        if syntheticCounts != expectedSyntheticCounts
            || !everySyntheticNeedleIsExactHostOnly
            || syntheticPrefix.contains("#if DEBUG")
            || count("#if UI_TEST_SUPPORT", in: syntheticPrefix) != 1
            || exactCloseAfterFixture == nil
            || stack.isEmpty == false
            || syntheticBlock.isEmpty
            || !syntheticNeedles.dropFirst().allSatisfy({
                count($0, in: syntheticBlock)
                    == expectedSyntheticCounts[$0, default: 0]
            })
            || count(quotedPhotoChangeKey, in: lateMediaBlock) != 1
            || count("] == \"1\", lastObservedPhotoLibraryChangeSequence > 0", in: lateMediaBlock) != 1
            || count("globalKey: \"ui-test:first-install-day-media-late\"", in: lateMediaBlock) != 1
        {
            gaps.append(
                "[first-install-media-gap-3] the complete synthetic base/late "
                    + "MediaRef block must live in one exact active UI host domain"
            )
        }

        for forbidden in [
            "performRepositoryMutation(",
            "FileJournalRepository",
            "JournalManagedAuthority",
            "CloudKit",
            "SQLite",
            "PHPhotoLibrary",
            "requestAuthorization(",
            "performChanges(",
        ] where syntheticPrefix.contains(forbidden) {
            gaps.append(
                "[first-install-media-gap-4] synthetic block captured \(forbidden)"
            )
        }
        if count(disablePhotoKitFence, in: disablePhotoKitBlock) != 1
            || count(disablePhotoKitKey, in: disablePhotoKitBlock) != 1
            || !ordered(
                [
                    "Self.isIsolatedUITestJournalRoot(store.rootURL)",
                    disablePhotoKitKey,
                    "return []",
                    "#endif",
                ],
                in: disablePhotoKitBlock
            )
            || disablePhotoKitBlock.contains("currentPhotoPermissionWithTimeout()")
            || disablePhotoKitBlock.contains("requestAuthorization(")
            || disablePhotoKitBlock.contains("mediaRefs(on:")
        {
            gaps.append(
                "[first-install-media-gap-5] PhotoKit-disable bypass must be "
                    + "exact dedicated-support and isolated-root-first"
            )
        }
        for (realFallback, expectedCount) in [
            ("currentPhotoPermissionWithTimeout()", 1),
            ("mediaLibrary.requestAuthorization(timeoutSeconds: 12)", 1),
            ("library.mediaRefs(on: date)", 2),
        ] where count(realFallback, in: realFallbackSuffix) != expectedCount {
            gaps.append(
                "[first-install-media-gap-5] product PhotoKit fallback changed: "
                    + realFallback
            )
        }
        if count("#if", in: realFallbackSuffix) != 0
            || realFallbackSuffix.contains("usesUITestFirstInstallMediaFixture")
        {
            gaps.append(
                "[first-install-media-gap-5] product PhotoKit fallback became "
                    + "host-only or retained a synthetic predicate"
            )
        }

        let permissionOrFixture =
            "permissionState.canRead || usesUITestFirstInstallMediaFixture"
        let refreshPermissionGuard =
            "guard permissionState.canRead || "
                + "usesUITestFirstInstallMediaFixture else {\n"
                + "            return\n"
                + "        }"
        let observationPermissionGuard =
            "guard photoLibraryChangeObservationTask == nil,\n"
                + "              permissionState.canRead || "
                + "usesUITestFirstInstallMediaFixture\n"
                + "        else { return }"
        if count(permissionOrFixture, in: refresh) != 1
            || count(permissionOrFixture, in: observation) != 1
            || count(refreshPermissionGuard, in: refresh) != 1
            || count(observationPermissionGuard, in: observation) != 1
            || refresh.contains("#if")
            || observation.contains("#if")
            || count("usesUITestFirstInstallMediaFixture", in: readable) != 1
            || count("usesUITestFirstInstallMediaFixture", in: appModel) != 5
        {
            gaps.append(
                "[first-install-media-gap-6] the two real permission callers "
                    + "and one synthetic reader must remain exact"
            )
        }

        var firstInstallSourceReaders: Set<String> = []
        var photoChangeSourceReaders: Set<String> = []
        let sourcesRoot = repositoryRoot.appendingPathComponent(
            "Sources",
            isDirectory: true
        )
        if let enumerator = FileManager.default.enumerator(
            at: sourcesRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard url.pathExtension == "swift",
                      (try? url.resourceValues(
                        forKeys: [.isRegularFileKey]
                      ).isRegularFile) == true,
                      let contents = try? String(
                        contentsOf: url,
                        encoding: .utf8
                      )
                else { continue }
                let relativePath = String(
                    url.path.dropFirst(repositoryRoot.path.count + 1)
                )
                if contents.contains(quotedFirstInstallKey) {
                    firstInstallSourceReaders.insert(relativePath)
                }
                if contents.contains(quotedPhotoChangeKey) {
                    photoChangeSourceReaders.insert(relativePath)
                }
            }
        }
        if count(quotedFirstInstallKey, in: appModel) != 1
            || firstInstallSourceReaders
                != ["Sources/LocalJournalApp/AppModel.swift"]
            || count(quotedPhotoChangeKey, in: appModel) != 1
            || photoChangeSourceReaders != [
                "Sources/LocalJournalApp/AppModel.swift",
                "Sources/LocalJournalApp/PhotoKitMediaLibrary.swift",
            ]
        {
            gaps.append(
                "[first-install-media-gap-7] runtime key ownership escaped its "
                    + "exact AppModel predicate / PhotoKit producer set"
            )
        }

        let baseConsumer = bracedDeclaration(
            in: mobileUI,
            marker:
                "func testFirstInstallEntryAutomaticallyAttachesThatDaysMedia() throws"
        )
        let changeConsumer = bracedDeclaration(
            in: mobileUI,
            marker: "func testPhotoLibraryChangeAddsLateMediaToOfflineDraft() throws"
        )
        let sharedConsumerKeys = [
            "\"LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE\"",
            quotedFirstInstallKey,
            disablePhotoKitKey,
        ]
        // Two offline draft consumers plus the two media-placeholder
        // consumers added for issue #3.
        if count(quotedFirstInstallKey, in: mobileUI) != 4
            || count(quotedPhotoChangeKey, in: mobileUI) != 1
            || count(quotedFirstInstallKey, in: macUI) != 0
            || count(quotedPhotoChangeKey, in: macUI) != 0
            || !sharedConsumerKeys.allSatisfy({ count($0, in: baseConsumer) == 1 })
            || !sharedConsumerKeys.allSatisfy({ count($0, in: changeConsumer) == 1 })
            || count(quotedPhotoChangeKey, in: baseConsumer) != 0
            || count(quotedPhotoChangeKey, in: changeConsumer) != 1
        {
            gaps.append(
                "[first-install-media-gap-8] the two dedicated iOS consumers "
                    + "must retain their exact offline/media/PhotoKit inputs"
            )
        }
        let launcher = bracedDeclaration(
            in: mobileUI,
            marker:
                "private func launchApp(additionalEnvironment: [String: String] = [:]) -> XCUIApplication"
        )
        for launcherKey in [
            "\"LOCALJOURNAL_UI_TEST_ROOT_SUFFIX\"",
            "\"LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN\"",
            "\"LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER\"",
            disablePhotoKitKey,
        ] where count(launcherKey, in: launcher) != 1 {
            gaps.append(
                "[first-install-media-gap-9] isolated launcher lost "
                    + launcherKey
            )
        }
        let project = try text("project.yml")
        let identifierCharacters = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "_")
        )
        func tokenCount(_ token: String, in source: String) -> Int {
            source.components(
                separatedBy: identifierCharacters.inverted
            ).filter { $0 == token }.count
        }

        for hostTarget in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            guard let block = projectTargetBlock(
                named: hostTarget,
                in: project
            ), tokenCount("UI_TEST_SUPPORT", in: block) == 1 else {
                gaps.append(
                    "[first-install-media-gap-10] dedicated host lost "
                        + "UI_TEST_SUPPORT: " + hostTarget
                )
                continue
            }
        }
        for productTarget in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            guard let block = projectTargetBlock(
                named: productTarget,
                in: project
            ), tokenCount("UI_TEST_SUPPORT", in: block) == 0 else {
                gaps.append(
                    "[first-install-media-gap-11] product target gained "
                        + "UI_TEST_SUPPORT: " + productTarget
                )
                continue
            }
        }

        XCTAssertEqual(
            gaps,
            [],
            "[first-install-media-gap] " + gaps.joined(separator: "\n")
        )
    }

    func testPhotoKitChangeEventFixtureRequiresDedicatedHostRootSessionAuthorityAndOwnedProducerContract() throws {
        let photoKit = try text(
            "Sources/LocalJournalApp/PhotoKitMediaLibrary.swift"
        )
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let mobileUI = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUI = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )
        func count(_ needle: String, in source: String) -> Int {
            source.components(separatedBy: needle).count - 1
        }

        func bracedDeclaration(
            in source: String,
            marker: String
        ) -> String {
            guard let markerRange = source.range(of: marker),
                  let open = source[
                    markerRange.lowerBound...
                  ].firstIndex(of: "{") else { return "" }
            var depth = 0
            var index = open
            while index < source.endIndex {
                switch source[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(source[markerRange.lowerBound...index])
                    }
                default:
                    break
                }
                index = source.index(after: index)
            }
            return ""
        }

        let changeEvents = bracedDeclaration(
            in: photoKit,
            marker: "public func changeEvents("
        )
        let disabledFixture = bracedDeclaration(
            in: changeEvents,
            marker: "if Self.isDisabledForIsolatedTesting"
        )
        let photoChangeKey =
            "\"LOCALJOURNAL_UI_TEST_PHOTO_CHANGE_MEDIA\""
        let disablePhotoKitKey =
            "\"LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT\""
        var gaps: [String] = []

        struct ConditionalFrame {
            let isExactUITestSupport: Bool
            var isActiveBranch: Bool
        }
        let fixtureNeedles = [
            photoChangeKey,
            "Task.sleep(nanoseconds: 1_100_000_000)",
            "continuation.yield(PhotoLibraryChangeEvent(sequence: 1))",
        ]
        var stack: [ConditionalFrame] = []
        var fixtureCounts = Dictionary(
            uniqueKeysWithValues: fixtureNeedles.map { ($0, 0) }
        )
        var everyFixtureNeedleIsExactHostOnly = true
        for lineSlice in disabledFixture.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ) {
            let line = String(lineSlice)
            let trimmed = line.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            if trimmed.hasPrefix("#if ") {
                stack.append(
                    ConditionalFrame(
                        isExactUITestSupport:
                            trimmed == "#if UI_TEST_SUPPORT",
                        isActiveBranch: true
                    )
                )
                continue
            }
            if trimmed.hasPrefix("#elseif ") || trimmed == "#else" {
                if !stack.isEmpty {
                    stack[stack.count - 1].isActiveBranch = false
                }
                continue
            }
            if trimmed == "#endif" {
                if !stack.isEmpty { stack.removeLast() }
                continue
            }
            for needle in fixtureNeedles {
                let occurrences = count(needle, in: line)
                guard occurrences > 0 else { continue }
                fixtureCounts[needle, default: 0] += occurrences
                let exactFrames = stack.filter(\.isExactUITestSupport)
                if exactFrames.isEmpty
                    || !exactFrames.allSatisfy(\.isActiveBranch)
                {
                    everyFixtureNeedleIsExactHostOnly = false
                }
            }
        }
        let expectedFixtureCounts = Dictionary(
            uniqueKeysWithValues: fixtureNeedles.map { ($0, 1) }
        )
        if changeEvents.isEmpty
            || disabledFixture.isEmpty
            || fixtureCounts != expectedFixtureCounts
            || !everyFixtureNeedleIsExactHostOnly
            || count("#if UI_TEST_SUPPORT", in: disabledFixture) != 1
            || disabledFixture.contains("#if DEBUG")
            || disabledFixture.contains("LOCALJOURNAL_LOCAL_BUILD")
            || !changeEvents.contains(
                "allowsUITestPhotoChangeFixture: Bool = false"
            )
            || count(
                "allowsUITestPhotoChangeFixture",
                in: disabledFixture
            ) != 1
        {
            gaps.append(
                "[photo-change-media-gap-1] fake producer must be exact "
                    + "UI_TEST_SUPPORT and require root-bound fixture eligibility"
            )
        }

        let ownedProducerNeedles = [
            "let producerTask = Task {",
            "do {",
            "try await Task.sleep(nanoseconds: 1_100_000_000)",
            "guard !Task.isCancelled else",
            "continuation.onTermination = { _ in",
            "producerTask.cancel()",
        ]
        if disabledFixture.contains("Task.detached")
            || !ownedProducerNeedles.allSatisfy({
                count($0, in: disabledFixture) == 1
            })
            || count(
                "continuation.yield(PhotoLibraryChangeEvent(sequence: 1))",
                in: disabledFixture
            ) != 1
            || count("continuation.finish()", in: disabledFixture) != 4
        {
            gaps.append(
                "[photo-change-media-gap-2] one owned cancellable producer must "
                    + "finish every disabled path and emit sequence 1 once"
            )
        }

        let observation = bracedDeclaration(
            in: appModel,
            marker: "private func startPhotoLibraryChangeObservationIfNeeded()"
        )
        let debounce = bracedDeclaration(
            in: appModel,
            marker: "private func schedulePhotoLibraryChangeRefresh("
        )
        let reset = bracedDeclaration(
            in: appModel,
            marker: "private func resetPhotoLibraryChangeObservationState()"
        )
        let clearRoot = bracedDeclaration(
            in: appModel,
            marker: "private func clearAppliedJournalRootState()"
        )
        let applyRoot = bracedDeclaration(
            in: appModel,
            marker: "private func applyPreparedJournalRoot("
        )
        let expectedSession = "expectedPhotoChangeRootSession"
        let rootSessionCheck =
            "rootCoordinator.isCurrent(expectedPhotoChangeRootSession)"
        let repositoryRootCheck =
            "journalRepositoryRootID == expectedPhotoChangeRepositoryRootID"
        if count(
            "let expectedPhotoChangeRootSession = rootCoordinator.snapshot().currentSession",
            in: observation
        ) != 1
            || count(
                "let expectedPhotoChangeRepositoryRootID = journalRepositoryRootID",
                in: observation
            ) != 1
            || count(
                "allowsUITestPhotoChangeFixture: usesUITestFirstInstallMediaFixture",
                in: observation
            ) != 1
            || count(rootSessionCheck, in: observation) < 2
            || count(repositoryRootCheck, in: observation) < 1
            || !observation.contains(
                "schedulePhotoLibraryChangeRefresh(\n"
                    + "                    expectedRootSession: " + expectedSession
            )
            || count(rootSessionCheck, in: debounce) < 2
            || count(repositoryRootCheck, in: debounce) < 2
            || !debounce.contains(
                "expectedRootSession: JournalRootSessionIdentity"
            )
            || !debounce.contains(
                "expectedRepositoryRootID: JournalRootID"
            )
            || reset.isEmpty
            || count("photoLibraryChangeObservationTask?.cancel()", in: reset) != 1
            || count("photoLibraryChangeObservationTask = nil", in: reset) != 1
            || count("photoLibraryChangeDebounceTask?.cancel()", in: reset) != 1
            || count("photoLibraryChangeDebounceTask = nil", in: reset) != 1
            || count("lastObservedPhotoLibraryChangeSequence = 0", in: reset) != 1
            || count(
                "resetPhotoLibraryChangeObservationState()",
                in: clearRoot
            ) != 1
            || count(
                "resetPhotoLibraryChangeObservationState()",
                in: applyRoot
            ) != 1
        {
            gaps.append(
                "[photo-change-media-gap-3] event and debounce must stay bound "
                    + "to one current session/root and reset on root lifecycle"
            )
        }

        let disabledEnd = changeEvents.range(of: disabledFixture)?.upperBound
        let realSuffix = disabledEnd.map {
            String(changeEvents[$0...])
        } ?? ""
        for (needle, expectedCount) in [
            ("let identifier = UUID()", 1),
            ("changeContinuations[identifier] = continuation", 1),
            ("continuation.onTermination = { [weak self] _ in", 1),
            ("changeContinuations.removeValue(forKey: identifier)", 1),
            ("PHPhotoLibrary.shared().register(self)", 1),
        ] where count(needle, in: realSuffix) != expectedCount {
            gaps.append(
                "[photo-change-media-gap-4] real PhotoKit observer changed: \(needle)"
            )
        }
        if realSuffix.contains("#if")
            || count("PHPhotoLibrary.shared().unregisterChangeObserver(self)", in: photoKit) != 1
            || count("assetCache.removeAllObjects()", in: photoKit) != 1
            || count("missingAssetDates.removeAll()", in: photoKit) != 1
            || count("photoChangeSequence += 1", in: photoKit) != 1
            || count("continuation.yield(eventAndContinuations.0)", in: photoKit) != 1
        {
            gaps.append(
                "[photo-change-media-gap-4] real observer/cache/deinit path drifted"
            )
        }

        for forbidden in [
            "performRepositoryMutation(",
            "FileJournalRepository",
            "JournalManagedAuthority",
            "CloudKit",
            "SQLite",
            "performChanges(",
            "requestAuthorization(",
        ] where disabledFixture.contains(forbidden) {
            gaps.append(
                "[photo-change-media-gap-5] fake producer captured \(forbidden)"
            )
        }

        let changeConsumer = bracedDeclaration(
            in: mobileUI,
            marker: "func testPhotoLibraryChangeAddsLateMediaToOfflineDraft() throws"
        )
        for required in [
            "\"LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE\"",
            "\"LOCALJOURNAL_UI_TEST_FIRST_INSTALL_MEDIA\"",
            photoChangeKey,
            disablePhotoKitKey,
        ] where count(required, in: changeConsumer) != 1 {
            gaps.append(
                "[photo-change-media-gap-6] iOS consumer lost exact \(required)"
            )
        }
        let launcher = bracedDeclaration(
            in: mobileUI,
            marker:
                "private func launchApp(additionalEnvironment: [String: String] = [:]) -> XCUIApplication"
        )
        for required in [
            "\"LOCALJOURNAL_UI_TEST_ROOT_SUFFIX\"",
            "\"LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN\"",
            "\"LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER\"",
            disablePhotoKitKey,
        ] where count(required, in: launcher) != 1 {
            gaps.append(
                "[photo-change-media-gap-6] isolated launcher lost exact \(required)"
            )
        }
        if count(photoChangeKey, in: mobileUI) != 1
            || count(photoChangeKey, in: macUI) != 0
        {
            gaps.append(
                "[photo-change-media-gap-6] PHOTO_CHANGE consumer set drifted"
            )
        }

        let project = try text("project.yml")
        let identifierCharacters = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "_")
        )
        func tokenCount(_ token: String, in source: String) -> Int {
            source.components(
                separatedBy: identifierCharacters.inverted
            ).filter { $0 == token }.count
        }
        for host in [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ] {
            guard let block = projectTargetBlock(named: host, in: project),
                  tokenCount("UI_TEST_SUPPORT", in: block) == 1 else {
                gaps.append(
                    "[photo-change-media-gap-7] host lost UI_TEST_SUPPORT: \(host)"
                )
                continue
            }
        }
        for product in [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ] {
            guard let block = projectTargetBlock(named: product, in: project),
                  tokenCount("UI_TEST_SUPPORT", in: block) == 0 else {
                gaps.append(
                    "[photo-change-media-gap-7] product gained UI_TEST_SUPPORT: \(product)"
                )
                continue
            }
        }

        XCTAssertEqual(
            gaps,
            [],
            "[photo-change-media-gap] " + gaps.joined(separator: "\n")
        )
    }

    func testFirstInstallOfflineFixtureRequiresDedicatedHostRootSessionAndICloudResolverLifecycleContract() throws {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let mobileUI = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUI = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )

        func count(_ needle: String, in source: String) -> Int {
            source.components(separatedBy: needle).count - 1
        }

        func bracedDeclaration(
            in source: String,
            marker: String
        ) -> String {
            guard let markerRange = source.range(of: marker),
                  let open = source[
                    markerRange.lowerBound...
                  ].firstIndex(of: "{") else { return "" }
            var depth = 0
            var index = open
            while index < source.endIndex {
                switch source[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(source[markerRange.lowerBound...index])
                    }
                default:
                    break
                }
                index = source.index(after: index)
            }
            return ""
        }

        let offlineKey =
            "\"LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE\""
        let fixturePredicate = "usesUITestFirstInstallOfflineFixture"
        let fixture = bracedDeclaration(
            in: appModel,
            marker: "private var \(fixturePredicate): Bool"
        )
        let unavailable = bracedDeclaration(
            in: appModel,
            marker: "var isOfficialICloudJournalUnavailable: Bool"
        )
        let draftStoreURL = bracedDeclaration(
            in: appModel,
            marker: "private static func firstInstallDraftStoreURL()"
        )
        var gaps: [String] = []

        let expectedFixture = """
        private var usesUITestFirstInstallOfflineFixture: Bool {
                #if UI_TEST_SUPPORT
                guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
                    return false
                }
                return ProcessInfo.processInfo.environment[
                    "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE"
                ] == "1"
                #else
                return false
                #endif
            }
        """
        let productFallback =
            "return !isFreeProvisioningBuild\n"
                + "            && !Self.usesUITestLocalJournalRoot\n"
                + "            && !JournalStore.isAppICloudContainerRoot(store.rootURL)"
        let storePathNeedles = [
            "let environment = ProcessInfo.processInfo.environment",
            "let suffix = environment[\"LOCALJOURNAL_UI_TEST_ROOT_SUFFIX\"]",
            "let rawToken = environment[\"LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN\"]",
            "let token = UUID(uuidString: rawToken)",
            "let isolatedDocuments = JournalStore.isolatedUITestDocumentsRootURL(",
            "environment: environment",
            ".appendingPathComponent(\"UI Tests\", isDirectory: true)",
            ".appendingPathComponent(suffix, isDirectory: true)",
            ".appendingPathComponent(token.uuidString.lowercased(), isDirectory: true)",
            ".appendingPathComponent(\"first-install-drafts-v1.json\")",
        ]
        let isolationRange = draftStoreURL.range(
            of: "let isolatedDocuments = JournalStore.isolatedUITestDocumentsRootURL("
        )
        let appSupportRange = draftStoreURL.range(
            of: ".appendingPathComponent(\"UI Tests\", isDirectory: true)"
        )
        var offlineSourceReaders: Set<String> = []
        let sourcesRoot = repositoryRoot.appendingPathComponent(
            "Sources",
            isDirectory: true
        )
        if let enumerator = FileManager.default.enumerator(
            at: sourcesRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard url.pathExtension == "swift",
                      (try? url.resourceValues(
                        forKeys: [.isRegularFileKey]
                      ).isRegularFile) == true,
                      let contents = try? String(
                        contentsOf: url,
                        encoding: .utf8
                      )
                else { continue }
                if contents.contains(offlineKey) {
                    offlineSourceReaders.insert(
                        String(
                            url.path.dropFirst(
                                repositoryRoot.path.count + 1
                            )
                        )
                    )
                }
            }
        }
        if fixture != expectedFixture
            || fixture.contains("DEBUG")
            || fixture.contains("LOCALJOURNAL_LOCAL_BUILD")
            || count(offlineKey, in: fixture) != 1
            || count(offlineKey, in: appModel) != 1
            || offlineSourceReaders != [
                "Sources/LocalJournalApp/AppModel.swift"
            ]
            || count("if \(fixturePredicate) {", in: unavailable) != 1
            || count(productFallback, in: unavailable) != 1
            || unavailable.contains("#if")
            || count("#if UI_TEST_SUPPORT", in: draftStoreURL) != 1
            || draftStoreURL.contains("#if DEBUG")
            || draftStoreURL.contains("LOCALJOURNAL_LOCAL_BUILD")
            || !storePathNeedles.allSatisfy({
                count($0, in: draftStoreURL) == 1
            })
            || isolationRange == nil
            || appSupportRange == nil
            || isolationRange!.lowerBound >= appSupportRange!.lowerBound
            || count("return defaultURL", in: draftStoreURL) != 1
        {
            gaps.append(
                "[first-install-offline-gap-1] OFFLINE must be exact host-only "
                    + "and isolated-root-bound, while its token-owned draft "
                    + "path and product fallback remain active"
            )
        }

        let resolver = bracedDeclaration(
            in: appModel,
            marker: "private static func resolveAppICloudRootURLRetainingLateResult()"
        )
        let schedule = bracedDeclaration(
            in: appModel,
            marker: "private func scheduleICloudContainerAttachmentIfNeeded()"
        )
        let firstFixtureReject = schedule.range(
            of: "guard !\(fixturePredicate),"
        )
        let resolverStart = schedule.range(
            of: "iCloudContainerResolutionTask = Task"
        )
        let awaitedResolver = schedule.range(
            of: "guard let resolvedRoot = await Self\n"
                + "                .resolveAppICloudRootURLRetainingLateResult()"
        )
        let secondFixtureReject = schedule.range(
            of: "!self.\(fixturePredicate)",
            range: awaitedResolver.map {
                $0.upperBound..<schedule.endIndex
            } ?? schedule.startIndex..<schedule.endIndex
        )
        let realSync = schedule.range(
            of: "await self.performICloudJournalSyncAttempt("
        )
        if count(fixturePredicate, in: schedule) != 2
            || firstFixtureReject == nil
            || resolverStart == nil
            || firstFixtureReject!.lowerBound >= resolverStart!.lowerBound
            || awaitedResolver == nil
            || secondFixtureReject == nil
            || realSync == nil
            || secondFixtureReject!.lowerBound >= realSync!.lowerBound
            || count("RetainedBackgroundResolver.value", in: resolver) != 1
            || count("JournalStore.appICloudRootURL()", in: resolver) != 1
            || resolver.contains(offlineKey)
            || resolver.contains("#if UI_TEST_SUPPORT")
        {
            gaps.append(
                "[first-install-offline-gap-2] fixture must be rejected before "
                    + "and after the await without disabling the real retained resolver"
            )
        }

        let reset = bracedDeclaration(
            in: appModel,
            marker: "private func resetICloudContainerResolutionState()"
        )
        let clearRoot = bracedDeclaration(
            in: appModel,
            marker: "private func clearAppliedJournalRootState()"
        )
        let applyRoot = bracedDeclaration(
            in: appModel,
            marker: "private func applyPreparedJournalRoot("
        )
        let expectedBindings = [
            "let expectedRootSession = rootCoordinator.snapshot().currentSession",
            "let expectedRepositoryRootID = journalRepositoryRootID",
            "let expectedRootURL = store.rootURL.standardizedFileURL",
            "rootCoordinator.isCurrent(expectedRootSession)",
            "journalRepositoryRootID == expectedRepositoryRootID",
            "store.rootURL.standardizedFileURL == expectedRootURL",
        ]
        if !expectedBindings.allSatisfy({ count($0, in: schedule) == 1 })
            || reset.isEmpty
            || count(
                "if iCloudContainerResolutionGeneration < UInt64.max",
                in: reset
            ) != 1
            || count(
                "iCloudContainerResolutionGeneration += 1",
                in: reset
            ) != 1
            || count("iCloudContainerResolutionTask?.cancel()", in: reset) != 1
            || count("iCloudContainerResolutionTask = nil", in: reset) != 1
            || count(
                "resetICloudContainerResolutionState()",
                in: clearRoot
            ) != 1
            || count(
                "resetICloudContainerResolutionState()",
                in: applyRoot
            ) != 1
            || count(
                "resetICloudContainerResolutionState()",
                in: appModel
            ) != 3
        {
            gaps.append(
                "[first-install-offline-gap-3] resolver must bind one current "
                    + "session/repository root/root URL and reset on root lifecycle"
            )
        }

        let consumerIdentities = [
            "testFirstInstallCanWriteImmediatelyAndRestoreBeforeICloudIsReady",
            "testFirstInstallDetailMoveToTrashIsRecoverableBeforeICloudIsReady",
            "testFirstInstallAddAndKeyboardToolbarWorkBeforeICloudIsReady",
            "testFirstInstallEntryAutomaticallyAttachesThatDaysMedia",
            "testPhotoLibraryChangeAddsLateMediaToOfflineDraft",
            "testFirstInstallPromptsUsesProtectedDraftAndRestoresAfterRelaunch",
            "testOfflinePlusCreatesTwoDistinctSameDayDrafts",
        ]
        let consumerDeclarations = consumerIdentities.map {
            bracedDeclaration(in: mobileUI, marker: "func \($0)() throws")
        }
        let launcher = bracedDeclaration(
            in: mobileUI,
            marker:
                "private func launchApp(additionalEnvironment: [String: String] = [:]) -> XCUIApplication"
        )
        let launcherKeys = [
            "\"LOCALJOURNAL_UI_TEST_ROOT_SUFFIX\"",
            "\"LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN\"",
            "\"LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER\"",
            "\"LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT\"",
        ]
        let project = try text("project.yml")
        let identifierCharacters = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "_")
        )
        func tokenCount(_ token: String, in source: String) -> Int {
            source.components(
                separatedBy: identifierCharacters.inverted
            ).filter { $0 == token }.count
        }
        let hosts = [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ]
        let products = [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ]
        let forbiddenFixtureAuthority = [
            "performRepositoryMutation(",
            "FileJournalRepository",
            "JournalManagedAuthority",
            "CloudKit",
            "SQLite",
            "url(forUbiquityContainerIdentifier:",
            "PHPhotoLibrary",
            "performChanges(",
        ]
        let topologyIsExact = consumerDeclarations.count == 7
            && consumerDeclarations.allSatisfy({ !$0.isEmpty })
            && consumerDeclarations.reduce(0) {
                $0 + count(offlineKey, in: $1)
            } == 8
            && count(offlineKey, in: mobileUI) == 8
            && count(offlineKey, in: macUI) == 0
            && launcherKeys.allSatisfy({ count($0, in: launcher) == 1 })
            && hosts.allSatisfy({ target in
                projectTargetBlock(named: target, in: project).map {
                    tokenCount("UI_TEST_SUPPORT", in: $0) == 1
                } == true
            })
            && products.allSatisfy({ target in
                projectTargetBlock(named: target, in: project).map {
                    tokenCount("UI_TEST_SUPPORT", in: $0) == 0
                } == true
            })
            && forbiddenFixtureAuthority.allSatisfy({
                !fixture.contains($0) && !draftStoreURL.contains($0)
            })
        if !topologyIsExact {
            gaps.append(
                "[first-install-offline-gap-1] consumer/host topology or "
                    + "forbidden alternate-authority boundary drifted"
            )
        }

        XCTAssertEqual(
            gaps,
            [],
            "[first-install-offline-gap] " + gaps.joined(separator: "\n")
        )
    }

    func testAppModelRootTransitionLoadDelayRequiresDedicatedHostCompilationAndCandidateVetoContract()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let editor = try text("Sources/LocalJournalApp/EditorFeatureView.swift")
        let mobileUI = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUI = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )
        let project = try text("project.yml")

        func count(_ needle: String, in source: String) -> Int {
            source.components(separatedBy: needle).count - 1
        }

        func bracedDeclaration(
            in source: String,
            marker: String
        ) -> String {
            guard let markerRange = source.range(of: marker),
                  let open = source[
                    markerRange.lowerBound...
                  ].firstIndex(of: "{") else { return "" }
            var depth = 0
            var index = open
            while index < source.endIndex {
                switch source[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(source[markerRange.lowerBound...index])
                    }
                default:
                    break
                }
                index = source.index(after: index)
            }
            return ""
        }

        func ordered(_ needles: [String], in source: String) -> Bool {
            var cursor = source.startIndex
            for needle in needles {
                guard let range = source.range(
                    of: needle,
                    range: cursor..<source.endIndex
                ) else { return false }
                cursor = range.upperBound
            }
            return true
        }

        let delayKey =
            "\"LOCALJOURNAL_UI_TEST_ROOT_TRANSITION_LOAD_DELAY_MS\""
        let helperMarker =
            "nonisolated private static var "
                + "uiTestRootTransitionLoadDelayNanoseconds: UInt64?"
        let helper = bracedDeclaration(
            in: appModel,
            marker: helperMarker
        )
        let transition = bracedDeclaration(
            in: appModel,
            marker: "private func transitionJournalRoot("
        )
        let clonePredicate = bracedDeclaration(
            in: appModel,
            marker:
                "nonisolated private static func "
                    + "isIsolatedUITestTimelineCloneRoot(_ url: URL) -> Bool"
        )
        let fixtureMethod = bracedDeclaration(
            in: appModel,
            marker: "func forceTimelineRootFenceForUITest() async"
        )
        let fixtureCopy = bracedDeclaration(
            in: appModel,
            marker: "private func copyTimelineRootFixtureForUITest("
        )
        let dynamicConsumer = bracedDeclaration(
            in: mobileUI,
            marker:
                "func testRootTransitionAbortsWhenDraftBecomesDirtyDuringCandidateLoad() throws"
        )
        let launcher = bracedDeclaration(
            in: mobileUI,
            marker:
                "private func launchApp(additionalEnvironment: [String: String] = [:]) -> XCUIApplication"
        )

        var sourceReaders: Set<String> = []
        let sourcesRoot = repositoryRoot.appendingPathComponent(
            "Sources",
            isDirectory: true
        )
        if let enumerator = FileManager.default.enumerator(
            at: sourcesRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard url.pathExtension == "swift",
                      (try? url.resourceValues(
                        forKeys: [.isRegularFileKey]
                      ).isRegularFile) == true,
                      let contents = try? String(
                        contentsOf: url,
                        encoding: .utf8
                      ),
                      contents.contains(delayKey)
                else { continue }
                sourceReaders.insert(
                    String(
                        url.path.dropFirst(repositoryRoot.path.count + 1)
                    )
                )
            }
        }

        var gaps: [String] = []
        var unexpected: [String] = []

        let expectedActivePrefix =
            helperMarker + " {\n"
                + "        #if UI_TEST_SUPPORT\n"
                + "        guard let rawValue = ProcessInfo.processInfo.environment[\n"
                + "            \"LOCALJOURNAL_UI_TEST_ROOT_TRANSITION_LOAD_DELAY_MS\"\n"
                + "        ], let milliseconds = UInt64(rawValue) else { return nil }"
        if !helper.contains(expectedActivePrefix)
            || helper.contains("#if DEBUG")
            || helper.contains("LOCALJOURNAL_LOCAL_BUILD")
        {
            gaps.append(
                "[root-transition-load-delay-gap-1] helper must read the key "
                    + "only in the exact active UI_TEST_SUPPORT branch"
            )
        }

        let expectedProductTail =
            "return min(milliseconds, 10_000) * 1_000_000\n"
                + "        #else\n"
                + "        return nil\n"
                + "        #endif\n"
                + "    }"
        if !helper.contains(expectedProductTail)
            || count("#if UI_TEST_SUPPORT", in: helper) != 1
            || count("#else", in: helper) != 1
            || count("#endif", in: helper) != 1
            || count("return nil", in: helper) != 2
        {
            gaps.append(
                "[root-transition-load-delay-gap-2] every product compilation "
                    + "must return exact nil without retaining the key"
            )
        }

        let scalarContractIsExact = !helper.isEmpty
            && count(delayKey, in: helper) == 1
            && count("let milliseconds = UInt64(rawValue)", in: helper) == 1
            && count(
                "return min(milliseconds, 10_000) * 1_000_000",
                in: helper
            ) == 1
            && !helper.contains("Task.detached")
            && !helper.contains("max(milliseconds")
            && sourceReaders == ["Sources/LocalJournalApp/AppModel.swift"]
            && count(delayKey, in: appModel) == 1
        if !scalarContractIsExact {
            unexpected.append(
                "scalar parse/clamp or sole shipping-source ownership drifted"
            )
        }

        let loadStart = transition.range(of: "loadSnapshot: { validated, _ in")
        let commitStart = transition.range(of: "canCommit: { prepared, _ in")
        let loadRegion: String
        if let loadStart, let commitStart,
           loadStart.lowerBound < commitStart.lowerBound {
            loadRegion = String(
                transition[loadStart.lowerBound..<commitStart.lowerBound]
            )
        } else {
            loadRegion = ""
        }
        let exactDelayConsumer =
            "if Self.isIsolatedUITestTimelineCloneRoot(validated.url),\n"
                + "                       let delay = "
                + "Self.uiTestRootTransitionLoadDelayNanoseconds {\n"
                + "                        try await scheduler.sleep(nanoseconds: delay)\n"
                + "                    }"
        if count(
            "uiTestRootTransitionLoadDelayNanoseconds",
            in: appModel
        ) != 2
            || count(exactDelayConsumer, in: loadRegion) != 1
            || loadRegion.contains(
                "try? await scheduler.sleep(nanoseconds: delay)"
            )
            || !ordered(
                [
                    exactDelayConsumer,
                    "return try await Task.detached(priority: .userInitiated)",
                    "let isolatedUITestRootPrepared = try Self",
                    ".prepareCandidateJournalRootIfNeeded(validated)",
                ],
                in: loadRegion
            )
        {
            unexpected.append(
                "delay is not the sole throwing pre-snapshot timeline-clone consumer"
            )
        }

        let cloneNeedles = [
            "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER",
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE",
            "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX",
            "JournalStore.isolatedUITestDocumentsRootURL(",
            "LocalJournalUITests-\\(suffix)-TimelineClone",
            "JournalStore.canonicalRootIdentity(for: url)",
            "JournalStore.canonicalRootIdentity(for: expected)",
        ]
        let fixtureNeedles = [
            "guard shouldExposeUITestTimelineRootFenceControl,",
            "let target = entryMutationTarget(storageID: selectedEntry.id)",
            "let sourceRoot = store.rootURL.standardizedFileURL",
            "sourceRoot.lastPathComponent + \"-TimelineClone\"",
            "try copyTimelineRootFixtureForUITest(",
            "let job = TimelineMediaIndexJob(",
            "target: target",
            "let delayedIndex = Task { @MainActor [weak self] in",
            "await self?.indexTimelineMedia(job)",
            "_ = await transitionJournalRoot(",
            "allowsMissingManagedRoot: false",
            "_ = await delayedIndex.value",
        ]
        if clonePredicate.isEmpty
            || !ordered(cloneNeedles, in: clonePredicate)
            || fixtureMethod.isEmpty
            || !ordered(fixtureNeedles, in: fixtureMethod)
            || fixtureCopy.isEmpty
            || !ordered(
                [
                    "#if !SWIFT_PACKAGE",
                    "try JournalFixtureClone.copyExclusively(",
                    "#else",
                    "throw JournalRepositorySupportError."
                        + "isolatedTestingWriterUnavailable",
                    "#endif",
                ],
                in: fixtureCopy
            )
            || !appModel.contains(
                "#if UI_TEST_SUPPORT\n"
                    + "    func forceTimelineRootFenceForUITest() async {"
            )
            || count(
                "model.forceTimelineRootFenceForUITest()",
                in: editor
            ) != 1
        {
            unexpected.append(
                "timeline-clone root fence or host-only producer lifecycle drifted"
            )
        }

        let transitionNeedles = [
            "guard !hasUnsavedEditorDraft || isEditingFirstInstallDraft else",
            "let presentationGeneration = rootTransitionPresentationGeneration",
            "let previousRepositorySessionID = repositorySession?.id",
            "mutationAdmissionGate.closeAdmission(",
            "mutationAdmissionGate.waitUntilDrained(",
            "guard mutationAdmissionGate.claimAfterDrain(gateTransition)",
            "loadSnapshot: { validated, _ in",
            exactDelayConsumer,
            "canCommit: { prepared, _ in",
            "self.rootTransitionPresentationGeneration == presentationGeneration",
            "guard !self.hasUnsavedEditorDraft",
            "self.repositorySession?.id == previousRepositorySessionID",
            "makePreparedRepositorySession(prepared)",
            "self.mutationAdmissionGate.finishTransition(",
            "currentSession: candidateRepositorySession.id",
            "authorizedRepositorySession = candidateRepositorySession",
            "apply: { prepared, session in",
            "guard let authorizedRepositorySession else",
            "self.applyPreparedJournalRoot(",
            "self.journalRootSessionGeneration = session.rootGeneration",
            "case .cancelled, .invalidated, .stale:",
            "currentSession: previousRepositorySessionID",
            "rootTransitionPresentationGeneration == presentationGeneration",
            "isLoadingEntries = previousLoadingState",
            "return false",
        ]
        if transition.isEmpty
            || !ordered(transitionNeedles, in: transition)
            || count("self.applyPreparedJournalRoot(", in: transition) != 1
            || count(
                "self.journalRootSessionGeneration = session.rootGeneration",
                in: transition
            ) != 1
        {
            unexpected.append(
                "dirty/session/admission veto or non-apply cancellation order drifted"
            )
        }

        let consumerNeedles = [
            "\"LOCALJOURNAL_UI_TEST_MEDIA_FILTER\": \"1\"",
            "\"LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE\": \"1\"",
            "\"LOCALJOURNAL_UI_TEST_ROOT_TRANSITION_LOAD_DELAY_MS\": \"8000\"",
            "let originalGeneration = generation.label",
            "rootFence.tap()",
            "appendTextAndWaitForExactValue(dirtySuffix, in: bodyField)",
            "XCTAssertEqual(generation.label, originalGeneration)",
            "entryBodyContains(originalBody + dirtySuffix",
            "saveButton.tap()",
            "XCTAssertTrue(waitForAutosaveToSettle",
            "XCTAssertFalse(app.staticTexts[\"Save failed\"].exists)",
        ]
        let launcherKeys = [
            "\"LOCALJOURNAL_UI_TEST_ROOT_SUFFIX\"",
            "\"LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN\"",
            "\"LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER\"",
            "\"LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT\"",
        ]
        let identifierCharacters = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "_")
        )
        func tokenCount(_ token: String, in source: String) -> Int {
            source.components(
                separatedBy: identifierCharacters.inverted
            ).filter { $0 == token }.count
        }
        let hosts = [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ]
        let products = [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ]
        if dynamicConsumer.isEmpty
            || !ordered(consumerNeedles, in: dynamicConsumer)
            || count(delayKey, in: mobileUI) != 1
            || count(delayKey, in: macUI) != 0
            || !launcherKeys.allSatisfy({ count($0, in: launcher) == 1 })
            || !hosts.allSatisfy({ target in
                projectTargetBlock(named: target, in: project).map {
                    tokenCount("UI_TEST_SUPPORT", in: $0) == 1
                } == true
            })
            || !products.allSatisfy({ target in
                projectTargetBlock(named: target, in: project).map {
                    tokenCount("UI_TEST_SUPPORT", in: $0) == 0
                } == true
            })
        {
            unexpected.append(
                "one-iOS/zero-Mac consumer or dedicated-host topology drifted"
            )
        }

        XCTAssertEqual(
            unexpected,
            [],
            "[root-transition-load-delay-unexpected] "
                + unexpected.joined(separator: "\n")
        )
        XCTAssertEqual(
            gaps,
            [],
            "[root-transition-load-delay-gap] " + gaps.joined(separator: "\n")
        )
    }

    func testAppModelPendingSaveTerminalInjectionRequiresDedicatedHostCompilationAndSessionScopedOneShotContract()
        throws
    {
        let appModel = try text("Sources/LocalJournalApp/AppModel.swift")
        let editor = try text("Sources/LocalJournalApp/EditorFeatureView.swift")
        let mobileUI = try text(
            "Tests/LocalJournalUITests/LocalJournalMobileFlowTests.swift"
        )
        let macUI = try text(
            "Tests/LocalJournalMacUITests/LocalJournalMacSmokeTests.swift"
        )
        let project = try text("project.yml")

        func count(_ needle: String, in source: String) -> Int {
            source.components(separatedBy: needle).count - 1
        }

        func bracedDeclaration(
            in source: String,
            marker: String
        ) -> String {
            guard let markerRange = source.range(of: marker),
                  let open = source[
                    markerRange.lowerBound...
                  ].firstIndex(of: "{") else { return "" }
            var depth = 0
            var index = open
            while index < source.endIndex {
                switch source[index] {
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(source[markerRange.lowerBound...index])
                    }
                default:
                    break
                }
                index = source.index(after: index)
            }
            return ""
        }

        func ordered(_ needles: [String], in source: String) -> Bool {
            var cursor = source.startIndex
            for needle in needles {
                guard let range = source.range(
                    of: needle,
                    range: cursor..<source.endIndex
                ) else { return false }
                cursor = range.upperBound
            }
            return true
        }

        let rejectedKey =
            "\"LOCALJOURNAL_UI_TEST_SAVE_PENDING_REJECT\""
        let recoveryKey =
            "\"LOCALJOURNAL_UI_TEST_SAVE_PENDING_RECOVERY_REQUIRED\""
        let rejectedHelperMarker =
            "private func shouldInjectUITestPendingRejectedSave() -> Bool"
        let recoveryHelperMarker =
            "private func shouldInjectUITestPendingRecoveryRequiredSave() -> Bool"
        let rejectedHelper = bracedDeclaration(
            in: appModel,
            marker: rejectedHelperMarker
        )
        let recoveryHelper = bracedDeclaration(
            in: appModel,
            marker: recoveryHelperMarker
        )
        let expectedRejectedHelper = """
        private func shouldInjectUITestPendingRejectedSave() -> Bool {
                #if UI_TEST_SUPPORT
                guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
                    return false
                }
                return ProcessInfo.processInfo.environment[
                    "LOCALJOURNAL_UI_TEST_SAVE_PENDING_REJECT"
                ] == "1"
                #else
                return false
                #endif
            }
        """
        let expectedRecoveryHelper = """
        private func shouldInjectUITestPendingRecoveryRequiredSave() -> Bool {
                #if UI_TEST_SUPPORT
                guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
                    return false
                }
                return ProcessInfo.processInfo.environment[
                    "LOCALJOURNAL_UI_TEST_SAVE_PENDING_RECOVERY_REQUIRED"
                ] == "1"
                #else
                return false
                #endif
            }
        """

        var gaps: [String] = []
        var unexpected: [String] = []
        if rejectedHelper != expectedRejectedHelper
            || rejectedHelper.contains("#if DEBUG")
            || rejectedHelper.contains("LOCALJOURNAL_LOCAL_BUILD")
            || count(rejectedKey, in: rejectedHelper) != 1
        {
            gaps.append(
                "[save-pending-terminal-gap-1] rejected fixture helper must "
                    + "be exact UI_TEST_SUPPORT, isolated-root-first, and false in products"
            )
        }
        if recoveryHelper != expectedRecoveryHelper
            || recoveryHelper.contains("#if DEBUG")
            || recoveryHelper.contains("LOCALJOURNAL_LOCAL_BUILD")
            || count(recoveryKey, in: recoveryHelper) != 1
        {
            gaps.append(
                "[save-pending-terminal-gap-2] recovery fixture helper must "
                    + "be exact UI_TEST_SUPPORT, isolated-root-first, and false in products"
            )
        }

        var sourceReadersByKey: [String: Set<String>] = [
            rejectedKey: [],
            recoveryKey: [],
        ]
        let sourcesRoot = repositoryRoot.appendingPathComponent(
            "Sources",
            isDirectory: true
        )
        if let enumerator = FileManager.default.enumerator(
            at: sourcesRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard url.pathExtension == "swift",
                      (try? url.resourceValues(
                        forKeys: [.isRegularFileKey]
                      ).isRegularFile) == true,
                      let contents = try? String(
                        contentsOf: url,
                        encoding: .utf8
                      )
                else { continue }
                let relativePath = String(
                    url.path.dropFirst(repositoryRoot.path.count + 1)
                )
                for key in [rejectedKey, recoveryKey]
                where contents.contains(key) {
                    sourceReadersByKey[key, default: []].insert(relativePath)
                }
            }
        }
        let expectedReader: Set<String> = [
            "Sources/LocalJournalApp/AppModel.swift"
        ]
        if sourceReadersByKey[rejectedKey] != expectedReader
            || sourceReadersByKey[recoveryKey] != expectedReader
            || count(rejectedKey, in: appModel) != 1
            || count(recoveryKey, in: appModel) != 1
            || count("shouldInjectUITestPendingRejectedSave", in: appModel) != 2
            || count(
                "shouldInjectUITestPendingRecoveryRequiredSave",
                in: appModel
            ) != 2
        {
            unexpected.append(
                "runtime key reader or helper caller ownership drifted"
            )
        }

        let saveEntry = bracedDeclaration(
            in: appModel,
            marker: "func saveEntry("
        )
        let rejectedBranch = bracedDeclaration(
            in: saveEntry,
            marker: "if shouldInjectUITestPendingRejectedSave()"
        )
        let recoveryBranch = bracedDeclaration(
            in: saveEntry,
            marker: "if shouldInjectUITestPendingRecoveryRequiredSave()"
        )
        let realCASMarker =
            "if let base {\n"
                + "            guard base.locator.storageBasename == snapshotEntryID"
        let realCASBranch = bracedDeclaration(
            in: saveEntry,
            marker: realCASMarker
        )
        let branchOrder = [
            "if shouldInjectUITestPendingRejectedSave()",
            "if shouldInjectUITestPendingRecoveryRequiredSave()",
            "if shouldInjectUITestPendingConflictCopy()",
            realCASMarker,
        ]
        if !ordered(branchOrder, in: saveEntry)
            || rejectedBranch.isEmpty
            || recoveryBranch.isEmpty
            || realCASBranch.isEmpty
            || realCASBranch.contains(rejectedKey)
            || realCASBranch.contains(recoveryKey)
            || count("performDraftRepositoryMutation(", in: realCASBranch) != 1
            || !realCASBranch.contains("switch resolution")
        {
            unexpected.append(
                "rejected then recovery then real CAS branch order drifted"
            )
        }

        let sessionSnapshot =
            "let expectedSession = rootCoordinator.snapshot().currentSession"
        let sessionEquality =
            "self.rootCoordinator.snapshot().currentSession == expectedSession"
        let pendingRecord =
            ".pending(operationID: operationID, label: \"Saving entry\")"
        let pendingReturn =
            "return .pending(\n"
                + "                JournalPendingEntrySave(\n"
                + "                    operationID: operationID,\n"
                + "                    logicalID: logicalID\n"
                + "                )\n"
                + "            )"
        let rejectedMessage =
            "The isolated test repository rejected this save. Your draft was preserved."
        let recoveryMessage =
            "The isolated save committed but its projection needs recovery."
        let forbiddenSyntheticMutation = [
            "performDraftRepositoryMutation(",
            "performRepositoryMutation(",
            "applyPreparedJournalRoot(",
            "adoptSavedEntry(",
            "versionedState =",
        ]
        let rejectedContract =
            count("!didInjectUITestPendingRejectedSave", in: rejectedBranch) == 1
            && count("didInjectUITestPendingRejectedSave = true", in: rejectedBranch) == 1
            && count(sessionSnapshot, in: rejectedBranch) == 1
            && count(sessionEquality, in: rejectedBranch) == 1
            && count(pendingRecord, in: rejectedBranch) == 1
            && count("try await scheduler.sleep(nanoseconds: 650_000_000)", in: rejectedBranch) == 1
            && count(".failed(\n", in: rejectedBranch) == 1
            && count("message: message", in: rejectedBranch) == 1
            && count(rejectedMessage, in: rejectedBranch) == 1
            && count("self.statusMessage = message", in: rejectedBranch) == 1
            && count("self.publishRepositoryMutationCompletion()", in: rejectedBranch) == 1
            && count(pendingReturn, in: rejectedBranch) == 1
            && forbiddenSyntheticMutation.allSatisfy({
                !rejectedBranch.contains($0)
            })
        let recoveryContract =
            count("!didInjectUITestPendingRecoveryRequiredSave", in: recoveryBranch) == 1
            && count("didInjectUITestPendingRecoveryRequiredSave = true", in: recoveryBranch) == 1
            && count(sessionSnapshot, in: recoveryBranch) == 1
            && count(sessionEquality, in: recoveryBranch) == 1
            && count(pendingRecord, in: recoveryBranch) == 1
            && count("try await scheduler.sleep(nanoseconds: 650_000_000)", in: recoveryBranch) == 1
            && count(".recoveryRequired(\n", in: recoveryBranch) == 1
            && count("message: message", in: recoveryBranch) == 1
            && count(recoveryMessage, in: recoveryBranch) == 1
            && count("self.statusMessage = message", in: recoveryBranch) == 1
            && count("self.publishRepositoryMutationCompletion()", in: recoveryBranch) == 1
            && count(pendingReturn, in: recoveryBranch) == 1
            && forbiddenSyntheticMutation.allSatisfy({
                !recoveryBranch.contains($0)
            })
        if !rejectedContract || !recoveryContract {
            unexpected.append(
                "one-shot/session/terminal/status/completion/pending contract drifted"
            )
        }
        if count("private var didInjectUITestPendingRejectedSave = false", in: appModel) != 1
            || count(
                "private var didInjectUITestPendingRecoveryRequiredSave = false",
                in: appModel
            ) != 1
            || rejectedBranch.contains("didInjectUITestPendingRecoveryRequiredSave")
            || recoveryBranch.contains("didInjectUITestPendingRejectedSave")
        {
            unexpected.append("the two one-shot latches are no longer independent")
        }

        let registerPending = bracedDeclaration(
            in: editor,
            marker: "private func registerPendingDraftSave("
        )
        let reconcile = bracedDeclaration(
            in: editor,
            marker: "private func reconcilePendingDraftSaveIfNeeded()"
        )
        let recoveryStart = reconcile.range(of: "case .recoveryRequired:")
        let failedStart = reconcile.range(of: "case .failed:")
        let runningStart = reconcile.range(of: "case .running, .pending:")
        let recoveryEditorRegion: String
        let failedEditorRegion: String
        if let recoveryStart, let failedStart, let runningStart,
           recoveryStart.lowerBound < failedStart.lowerBound,
           failedStart.lowerBound < runningStart.lowerBound {
            recoveryEditorRegion = String(
                reconcile[recoveryStart.lowerBound..<failedStart.lowerBound]
            )
            failedEditorRegion = String(
                reconcile[failedStart.lowerBound..<runningStart.lowerBound]
            )
        } else {
            recoveryEditorRegion = ""
            failedEditorRegion = ""
        }
        let terminalForbidden = [
            "model.adoptSavedEntry(",
            "loadedDraftVersion =",
            "draftSaveState = .saved",
            "updateModelDraftDirty(false)",
            "dismiss(",
        ]
        if registerPending.isEmpty
            || !ordered(
                [
                    "pendingDraftLogicalID = pendingSave.logicalID",
                    "pendingDraftOperationID = pendingSave.operationID",
                    "pendingDraftSnapshot = snapshot",
                    "pendingDraftSaveKind = kind",
                    "draftSaveState = .pending",
                    "updateModelDraftDirty(true)",
                ],
                in: registerPending
            )
            || recoveryEditorRegion.isEmpty
            || !ordered(
                [
                    "pendingDraftOperationID = nil",
                    "pendingDraftLogicalID = nil",
                    "pendingDraftSnapshot = nil",
                    "draftSaveState = .recoveryRequired",
                    "updateModelDraftDirty(true)",
                    "return",
                ],
                in: recoveryEditorRegion
            )
            || failedEditorRegion.isEmpty
            || !ordered(
                [
                    "let rejectedSnapshot = pendingDraftSnapshot",
                    "let shouldRetryNewerDraft = rejectedSnapshot.map",
                    "!hasSameDraftContents($0, currentDraftSnapshot())",
                    "pendingDraftOperationID = nil",
                    "pendingDraftLogicalID = nil",
                    "pendingDraftSnapshot = nil",
                    "draftSaveState = .failed",
                    "updateModelDraftDirty(true)",
                    "if shouldRetryNewerDraft || shouldConvertCanonicalConflictToCopy",
                    "scheduleDeferredDraftRetry(for: loadedDraftInstanceID)",
                    "return",
                ],
                in: failedEditorRegion
            )
            || terminalForbidden.contains(where: {
                recoveryEditorRegion.contains($0)
                    || failedEditorRegion.contains($0)
            })
        {
            unexpected.append(
                "Editor pending terminal dirty/mounted/newer-retry semantics drifted"
            )
        }

        let rejectedMountedConsumer = bracedDeclaration(
            in: mobileUI,
            marker:
                "func testPendingRejectedCloseKeepsUnsavedDraftMounted() throws"
        )
        let recoveryMountedConsumer = bracedDeclaration(
            in: mobileUI,
            marker:
                "func testProjectionRecoveryTerminalExitsPendingAndKeepsDraftMounted() throws"
        )
        let newerRetryConsumer = bracedDeclaration(
            in: mobileUI,
            marker:
                "func testNewerDraftRetriesAfterEarlierPendingSaveIsRejected() throws"
        )
        let launcher = bracedDeclaration(
            in: mobileUI,
            marker:
                "private func launchApp(additionalEnvironment: [String: String] = [:]) -> XCUIApplication"
        )
        let rejectedConsumerNeedles = [
            rejectedKey + ": \"1\"",
            "waitForLabel(\"Save failed\"",
            "assertEditorTitle(title, in: app)",
            "entryBodyContains(",
            "XCTAssertFalse(app.buttons[\"mobile-add-button\"].exists)",
        ]
        let recoveryConsumerNeedles = [
            recoveryKey + ": \"1\"",
            "app.staticTexts[\"Reload required\"]",
            "XCTAssertNotEqual(",
            "\"Confirming save...\"",
            "assertEditorTitle(title, in: app)",
            "entryBodyContains(originalBody + suffix",
            "XCTAssertFalse(app.buttons[\"mobile-add-button\"].exists)",
        ]
        let retryConsumerNeedles = [
            rejectedKey + ": \"1\"",
            "saveButton.tap()",
            "appendTextAndWaitForExactValue(newerSuffix, in: bodyField)",
            "waitForAutosaveToSettle(in: app, timeout: 16)",
            "entryBodyContains(firstBody + newerSuffix",
            "XCTAssertFalse(app.staticTexts[\"Edited on another device\"].exists)",
        ]
        let launcherKeys = [
            "\"LOCALJOURNAL_UI_TEST_ROOT_SUFFIX\"",
            "\"LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN\"",
            "\"LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER\"",
            "\"LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT\"",
        ]
        let identifierCharacters = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "_")
        )
        func tokenCount(_ token: String, in source: String) -> Int {
            source.components(
                separatedBy: identifierCharacters.inverted
            ).filter { $0 == token }.count
        }
        let hosts = [
            "LocalJournal-iOS-UITestHost",
            "LocalJournal-macOS-UITestHost",
        ]
        let products = [
            "LocalJournal-iOS",
            "LocalJournal-iOS-Free",
            "LocalJournal-macOS",
            "LocalJournal-macOS-Local",
        ]
        if !rejectedConsumerNeedles.allSatisfy({
            count($0, in: rejectedMountedConsumer) == 1
        })
            || !recoveryConsumerNeedles.allSatisfy({
                count($0, in: recoveryMountedConsumer) == 1
            })
            || !retryConsumerNeedles.allSatisfy({
                count($0, in: newerRetryConsumer) == 1
            })
            || count(rejectedKey, in: mobileUI) != 2
            || count(recoveryKey, in: mobileUI) != 1
            || count(rejectedKey, in: macUI) != 0
            || count(recoveryKey, in: macUI) != 0
            || !launcherKeys.allSatisfy({ count($0, in: launcher) == 1 })
            || !hosts.allSatisfy({ target in
                projectTargetBlock(named: target, in: project).map {
                    tokenCount("UI_TEST_SUPPORT", in: $0) == 1
                } == true
            })
            || !products.allSatisfy({ target in
                projectTargetBlock(named: target, in: project).map {
                    tokenCount("UI_TEST_SUPPORT", in: $0) == 0
                } == true
            })
        {
            unexpected.append(
                "reader/caller or iOS-two-plus-one/Mac-zero topology drifted"
            )
        }

        XCTAssertEqual(
            unexpected,
            [],
            "[save-pending-terminal-unexpected] "
                + unexpected.joined(separator: "\n")
        )
        XCTAssertEqual(
            gaps,
            [],
            "[save-pending-terminal-gap] " + gaps.joined(separator: "\n")
        )
    }

    private var repositoryRoot: URL {
        if let explicitRoot = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_REPOSITORY_ROOT"
        ], !explicitRoot.isEmpty {
            return URL(fileURLWithPath: explicitRoot, isDirectory: true)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func shippingSources() throws
        -> [ShippingActivationBoundaryDetector.SourceFile]
    {
        var sources: [ShippingActivationBoundaryDetector.SourceFile] = []
        for relativeRoot in [
            "Sources/LocalJournalApp",
            "Sources/LocalJournalOfficial",
        ] {
            let root = repositoryRoot.appendingPathComponent(
                relativeRoot,
                isDirectory: true
            )
            let enumerator = try XCTUnwrap(
                FileManager.default.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                )
            )
            while let url = enumerator.nextObject() as? URL {
                guard url.pathExtension == "swift" else { continue }
                let resourceValues = try url.resourceValues(
                    forKeys: [.isRegularFileKey]
                )
                guard resourceValues.isRegularFile == true else { continue }
                let relativePath = String(
                    url.path.dropFirst(repositoryRoot.path.count + 1)
                )
                sources.append(
                    ShippingActivationBoundaryDetector.SourceFile(
                        relativePath: relativePath,
                        contents: try String(contentsOf: url, encoding: .utf8)
                    )
                )
            }
        }
        return sources.sorted { $0.relativePath < $1.relativePath }
    }

    private func canonicalScopeBoundarySources() throws
        -> [ShippingActivationBoundaryDetector.SourceFile]
    {
        var sources = try shippingSources()
        for relativeRoot in [
            "Sources/LocalJournalCloudKit",
            "Sources/LocalJournalCloudKitInternalSupport",
            "Sources/LocalJournalCloudKitAuditHost",
        ] {
            let cloudKitRoot = repositoryRoot.appendingPathComponent(
                relativeRoot,
                isDirectory: true
            )
            let cloudKitEnumerator = try XCTUnwrap(
                FileManager.default.enumerator(
                    at: cloudKitRoot,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                )
            )
            while let url = cloudKitEnumerator.nextObject() as? URL {
                guard url.pathExtension == "swift",
                      url.lastPathComponent
                        != "CloudKitDevelopmentAuditFixedLaneVerifier.swift" else {
                    continue
                }
                let relativePath = String(
                    url.path.dropFirst(repositoryRoot.path.count + 1)
                )
                sources.append(.init(
                    relativePath: relativePath,
                    contents: try String(contentsOf: url, encoding: .utf8)
                ))
            }
        }

        let scriptsRoot = repositoryRoot.appendingPathComponent(
            "scripts",
            isDirectory: true
        )
        let scriptsEnumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: scriptsRoot,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
        )
        while let url = scriptsEnumerator.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let relativePath = String(
                url.path.dropFirst(repositoryRoot.path.count + 1)
            )
            sources.append(.init(
                relativePath: relativePath,
                contents: try String(contentsOf: url, encoding: .utf8)
            ))
        }
        return sources.sorted { $0.relativePath < $1.relativePath }
    }

    private func text(_ relativePath: String) throws -> String {
        try String(
            contentsOf: repositoryRoot.appendingPathComponent(relativePath),
            encoding: .utf8
        )
    }

    private func projectTargetBlock(
        named name: String,
        in project: String
    ) -> String? {
        let pattern = "(?ms)^  "
            + NSRegularExpression.escapedPattern(for: name)
            + ":\\n(.*?)(?=^  [A-Za-z0-9][A-Za-z0-9_-]*:\\n|^schemes:|\\z)"
        let expression = try? NSRegularExpression(pattern: pattern)
        let range = NSRange(project.startIndex..., in: project)
        guard let match = expression?.firstMatch(
            in: project,
            range: range
        ),
        let blockRange = Range(match.range(at: 1), in: project) else {
            return nil
        }
        return String(project[blockRange])
    }

    private func packageTargetBlock(
        named name: String,
        in package: String
    ) -> String? {
        guard let targets = package.range(of: "targets: ["),
            let marker = package.range(
                of: "name: \"\(name)\"",
                range: targets.upperBound..<package.endIndex
            )
        else { return nil }
        let prefix = package[..<marker.lowerBound]
        guard let start = prefix.range(
            of: ".target(",
            options: .backwards
        )?.lowerBound else { return nil }
        let suffix = package[marker.upperBound...]
        let endings = [
            "\n        .target(",
            "\n        .executableTarget(",
            "\n        .testTarget(",
        ].compactMap { suffix.range(of: $0)?.lowerBound }
        let end = endings.min() ?? package.endIndex
        return String(package[start..<end])
    }
}

private struct ShippingActivationBoundaryDetector {
    struct SourceFile: Equatable {
        let relativePath: String
        let contents: String
    }

    struct Violation: Equatable, CustomStringConvertible {
        let relativePath: String
        let line: Int
        let symbol: String

        var description: String {
            "\(relativePath):\(line): forbidden shipping activation \(symbol)"
        }
    }

    private enum Allowance {
        case none
        case officialAllOffLink(requiredFragment: String)
    }

    private struct Rule {
        let expression: NSRegularExpression
        let allowance: Allowance

        init(_ pattern: String, allowance: Allowance = .none) {
            expression = try! NSRegularExpression(pattern: pattern)
            self.allowance = allowance
        }
    }

    private static let officialLinkPath =
        "Sources/LocalJournalOfficial/OfficialCloudKitFoundationLink.swift"
    private static let allOffCompositionFragment =
        "CloudKitProductionRuntimeComposition(\n"
        + "        capabilityPolicy: CloudKitProductionCapabilityPolicy()\n"
        + "    )"

    private static let rules: [Rule] = [
        Rule(
            #"(?<![A-Za-z0-9_])CloudKitProductionRuntimeComposition\s*\("#,
            allowance: .officialAllOffLink(
                requiredFragment: allOffCompositionFragment
            )
        ),
        Rule(
            #"(?<![A-Za-z0-9_])CloudKitProductionCapabilityPolicy\s*\("#,
            allowance: .officialAllOffLink(
                requiredFragment: allOffCompositionFragment
            )
        ),
        Rule(
            #"(?<![A-Za-z0-9_])CloudKitConcreteSyncEngineFactory\s*\.\s*production\s*\("#
        ),
        Rule(
            #"(?<![A-Za-z0-9_])CloudKitDevelopmentAuditCommand\s*\.\s*execute\s*\("#
        ),
        Rule(
            #"(?<![A-Za-z0-9_])CloudKitDevelopmentAuditSDKZoneService\s*\.\s*productionFactory\s*\("#
        ),
        Rule(
            #"(?<![A-Za-z0-9_])CloudKitProductionQA[A-Za-z0-9_]*(?![A-Za-z0-9_])"#
        ),
        Rule(
            #"(?<![A-Za-z0-9_])JournalManagedRemoteAuthority[A-Za-z0-9_]*(?![A-Za-z0-9_])"#
        ),
        Rule(
            #"(?<![A-Za-z0-9_])JournalManagedMedia[A-Za-z0-9_]*(?![A-Za-z0-9_])"#
        ),
        Rule(
            #"(?<![A-Za-z0-9_])JournalManagedReplacement[A-Za-z0-9_]*(?![A-Za-z0-9_])"#
        ),
    ]

    static func violations(in sources: [SourceFile]) -> [Violation] {
        sources.flatMap { source in
            rules.flatMap { rule in
                violations(for: rule, in: source)
            }
        }.sorted {
            ($0.relativePath, $0.line, $0.symbol)
                < ($1.relativePath, $1.line, $1.symbol)
        }
    }

    private static func violations(
        for rule: Rule,
        in source: SourceFile
    ) -> [Violation] {
        let contents = source.contents
        let fullRange = NSRange(contents.startIndex..., in: contents)
        let matches = rule.expression.matches(
            in: contents,
            range: fullRange
        )
        guard !matches.isEmpty else { return [] }
        if isPreciselyAllowed(
            rule.allowance,
            source: source,
            matchCount: matches.count
        ) {
            return []
        }
        let nsContents = contents as NSString
        return matches.map { match in
            let prefix = nsContents.substring(to: match.range.location)
            let line = prefix.reduce(into: 1) { count, character in
                if character == "\n" {
                    count += 1
                }
            }
            return Violation(
                relativePath: source.relativePath,
                line: line,
                symbol: nsContents.substring(with: match.range)
            )
        }
    }

    private static func isPreciselyAllowed(
        _ allowance: Allowance,
        source: SourceFile,
        matchCount: Int
    ) -> Bool {
        guard matchCount == 1 else { return false }
        switch allowance {
        case .none:
            return false
        case .officialAllOffLink(let requiredFragment):
            guard source.relativePath == officialLinkPath,
                  source.contents.contains(requiredFragment) else {
                return false
            }
            let forbiddenEnableFragments = [
                ".request(",
                "externalServiceFactory",
                "= true",
                "return true",
            ]
            return forbiddenEnableFragments.allSatisfy {
                !source.contents.contains($0)
            }
        }
    }
}
