import Foundation
import XCTest
@testable import LocalJournalCloudKit
@testable import LocalJournalCloudKitInternalSupport

final class Phase6CloudKitRedactionReplacementTests: XCTestCase {
    func testValidatedOriginalEnvelopeSatisfiesLogicalSlotWithoutReplacement() throws {
        let fixture = try RedactionReplacementFixture()

        let result = try fixture.verifier.verifyFreshRestore(
            baseline: fixture.baseline(for: [fixture.originalSlot]),
            slots: [fixture.originalSlot],
            operationRoots: []
        )

        XCTAssertEqual(result.logicalSlotCount, 1)
        XCTAssertEqual(
            result.logicalSlotRootDigest,
            fixture.baseline(for: [fixture.originalSlot]).logicalSlotRootDigest
        )
        XCTAssertEqual(result.originalEnvelopeCount, 1)
        XCTAssertEqual(result.redactionReplacementCount, 0)
    }

    func testDeletedOriginalAcceptsOnlyCompleteAcknowledgedReplacement() throws {
        let fixture = try RedactionReplacementFixture()
        let replacementSlot = fixture.replacementSlot()

        let result = try fixture.verifier.verifyFreshRestore(
            baseline: fixture.baseline(for: [replacementSlot]),
            slots: [replacementSlot],
            operationRoots: []
        )

        XCTAssertEqual(result.logicalSlotCount, 1)
        XCTAssertEqual(result.originalEnvelopeCount, 0)
        XCTAssertEqual(result.redactionReplacementCount, 1)
    }

    func testMissingInvalidOrUnacknowledgedManifestFailsClosed() throws {
        let fixture = try RedactionReplacementFixture()

        assertError(.missingRedactionManifest) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(manifest: nil)],
                operationRoots: []
            )
        }
        assertError(.invalidRedactionManifest) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(
                    manifest: fixture.manifest(isValid: false)
                )],
                operationRoots: []
            )
        }
        assertError(.redactionManifestNotAcknowledged) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(
                    manifest: fixture.manifest(isAcknowledged: false)
                )],
                operationRoots: []
            )
        }
    }

    func testMissingInvalidOrUnacknowledgedPurgeFenceFailsClosed() throws {
        let fixture = try RedactionReplacementFixture()

        assertError(.missingPurgeFence) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(fence: nil)],
                operationRoots: []
            )
        }
        assertError(.invalidPurgeFence) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(
                    fence: fixture.fence(isValid: false)
                )],
                operationRoots: []
            )
        }
        assertError(.purgeFenceNotAcknowledged) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(
                    fence: fixture.fence(isAcknowledged: false)
                )],
                operationRoots: []
            )
        }
    }

    func testMissingInvalidUnacknowledgedOrContentfulStubFailsClosed() throws {
        let fixture = try RedactionReplacementFixture()

        assertError(.missingRedactedStub) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(stub: nil)],
                operationRoots: []
            )
        }
        assertError(.invalidRedactedStub) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(
                    stub: fixture.stub(isValid: false)
                )],
                operationRoots: []
            )
        }
        assertError(.redactedStubNotAcknowledged) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(
                    stub: fixture.stub(isAcknowledged: false)
                )],
                operationRoots: []
            )
        }
        assertError(.redactedStubContainsContent(advertisedByteCount: 1)) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(
                    stub: fixture.stub(contentByteCount: 1)
                )],
                operationRoots: []
            )
        }
    }

    func testMissingInvalidUnacknowledgedAndDuplicateFencePagesFailClosed() throws {
        let fixture = try RedactionReplacementFixture()
        let pages = fixture.pages()

        assertError(.missingPurgeFencePage(ordinal: 1)) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(
                    fence: fixture.fence(),
                    pages: [pages[0]]
                )],
                operationRoots: []
            )
        }
        assertError(.invalidPurgeFencePage(ordinal: 1)) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(pages: [
                    pages[0], fixture.page(ordinal: 1, isValid: false),
                ])],
                operationRoots: []
            )
        }
        assertError(.purgeFencePageNotAcknowledged(ordinal: 1)) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(pages: [
                    pages[0], fixture.page(ordinal: 1, isAcknowledged: false),
                ])],
                operationRoots: []
            )
        }
        assertError(.duplicatePurgeFencePage(ordinal: 0)) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(
                    fence: fixture.fence(),
                    pages: [pages[0], pages[0], pages[1]]
                )],
                operationRoots: []
            )
        }
    }

    func testWrongFenceEntryAccountAndNamespaceBindingsFailClosed() throws {
        let fixture = try RedactionReplacementFixture()

        assertError(.purgeFenceBindingMismatch) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(manifest: fixture.manifest(
                    fenceDigest: fixture.digest("other-fence")
                ))],
                operationRoots: []
            )
        }
        assertError(.purgeFenceBindingMismatch) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(fence: fixture.fence(
                    entryDigest: fixture.digest("other-entry")
                ))],
                operationRoots: []
            )
        }
        assertError(.accountGenerationMismatch) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(stub: fixture.stub(
                    accountGeneration: 8
                ))],
                operationRoots: []
            )
        }
        assertError(.namespaceMismatch) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(pages: [
                    fixture.page(ordinal: 0, namespaceDigest: fixture.digest("other-namespace")),
                    fixture.page(ordinal: 1),
                ])],
                operationRoots: []
            )
        }
    }

    func testMixedOriginalAndReplacementEvidenceIsAmbiguous() throws {
        let fixture = try RedactionReplacementFixture()
        let replacement = try XCTUnwrap(fixture.replacementSlot().replacement)
        let mixed = CloudKitLogicalSlotEvidence(
            logicalSlotDigest: fixture.slotDigest,
            entryDigest: fixture.entryDigest,
            operationDigest: fixture.operationDigest,
            expectedOriginalEnvelopeDigest: fixture.envelopeDigest,
            expectedOriginalChunkManifestDigest: fixture.chunkManifestDigest,
            originalEnvelope: fixture.original(),
            replacement: replacement
        )

        assertError(.mixedOriginalAndReplacement) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baseline(for: [mixed]),
                slots: [mixed],
                operationRoots: []
            )
        }
    }

    func testInvalidOriginalEnvelopeDoesNotFallBackToAbsence() throws {
        let fixture = try RedactionReplacementFixture()
        let invalid = CloudKitLogicalSlotEvidence(
            logicalSlotDigest: fixture.slotDigest,
            entryDigest: fixture.entryDigest,
            operationDigest: fixture.operationDigest,
            expectedOriginalEnvelopeDigest: fixture.envelopeDigest,
            expectedOriginalChunkManifestDigest: fixture.chunkManifestDigest,
            originalEnvelope: fixture.original(isValid: false),
            replacement: nil
        )

        assertError(.invalidOriginalEnvelope) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baseline(for: [invalid]),
                slots: [invalid],
                operationRoots: []
            )
        }
    }

    func testOneAndManyPurgedBaselineEventsPreserveLogicalRootAndCount() throws {
        let fixture = try RedactionReplacementFixture()
        let one = fixture.replacementSlot()
        let many = (0..<6).map { fixture.replacementSlot(suffix: "-\($0)") }

        let oneBaseline = fixture.baseline(for: [one])
        let oneResult = try fixture.verifier.verifyFreshRestore(
            baseline: oneBaseline,
            slots: [one],
            operationRoots: []
        )
        XCTAssertEqual(oneResult.logicalSlotRootDigest, oneBaseline.logicalSlotRootDigest)
        XCTAssertEqual(oneResult.logicalSlotCount, oneBaseline.logicalSlotCount)

        let manyBaseline = fixture.baseline(for: many)
        let manyResult = try fixture.verifier.verifyFreshRestore(
            baseline: manyBaseline,
            slots: many.reversed(),
            operationRoots: []
        )
        XCTAssertEqual(manyResult.logicalSlotRootDigest, manyBaseline.logicalSlotRootDigest)
        XCTAssertEqual(manyResult.logicalSlotCount, manyBaseline.logicalSlotCount)
        XCTAssertEqual(manyResult.redactionReplacementCount, many.count)
    }

    func testOperationRootAcceptsOriginalAndRedactedMemberSubstitution() throws {
        let fixture = try RedactionReplacementFixture()
        let original = fixture.originalSlot(suffix: "-original")
        let redacted = fixture.replacementSlot(suffix: "-redacted")
        let slots = [original, redacted]
        let operation = fixture.operationRoot(for: slots)

        let result = try fixture.verifier.verifyFreshRestore(
            baseline: fixture.baseline(for: slots),
            slots: slots,
            operationRoots: [operation]
        )

        XCTAssertEqual(result.validatedOperationRootCount, 1)
        XCTAssertEqual(result.originalEnvelopeCount, 1)
        XCTAssertEqual(result.redactionReplacementCount, 1)
    }

    func testOperationRootWrongMemberRootMissingMemberAndBindingFailClosed() throws {
        let fixture = try RedactionReplacementFixture()
        let slot = fixture.replacementSlot()

        assertError(.operationMemberRootMismatch) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baseline(for: [slot]),
                slots: [slot],
                operationRoots: [fixture.operationRoot(
                    for: [slot],
                    memberRootDigest: fixture.digest("wrong-member-root")
                )]
            )
        }
        assertError(.operationMemberMissing) {
            let missingDigest = fixture.digest("missing-slot")
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baseline(for: [slot]),
                slots: [slot],
                operationRoots: [fixture.operationRoot(
                    memberSlotDigests: [missingDigest]
                )]
            )
        }
        assertError(.operationBindingMismatch) {
            let wrongOperation = fixture.operationRoot(
                for: [slot],
                operationDigest: fixture.digest("wrong-operation")
            )
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baseline(for: [slot]),
                slots: [slot],
                operationRoots: [wrongOperation]
            )
        }
    }

    func testFencePagesMustCoverOriginalEnvelopeAndChunkManifest() throws {
        let fixture = try RedactionReplacementFixture()
        let uncoveredPages = [
            fixture.page(
                ordinal: 0,
                coveredComponentDigests: [fixture.envelopeDigest]
            ),
            fixture.page(
                ordinal: 1,
                coveredComponentDigests: [fixture.digest("unrelated-component")]
            ),
        ]
        let fence = fixture.fence(pages: uncoveredPages)

        assertError(.deletedComponentNotCovered) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(
                    fence: fence,
                    pages: uncoveredPages
                )],
                operationRoots: []
            )
        }
    }

    func testAdvertisedSlotAndFencePageBoundsWinBeforeEvidenceInspection() throws {
        let fixture = try RedactionReplacementFixture(bounds: .init(
            maximumLogicalSlotCount: 2,
            maximumFencePageCount: 1,
            maximumCoveredComponentCount: 8,
            maximumOperationMemberCount: 8
        ))
        let invalidSlot = fixture.replacementSlot(manifest: fixture.manifest(isValid: false))

        assertError(.logicalSlotCountExceedsLimit(advertised: 3, limit: 2)) {
            let oversized = CloudKitBaselineLogicalSlotRoot(
                accountGeneration: 7,
                namespaceDigest: fixture.namespaceDigest,
                logicalSlotCount: 3,
                logicalSlotRootDigest: fixture.digest("irrelevant-root")
            )
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: oversized,
                slots: [invalidSlot],
                operationRoots: []
            )
        }

        assertError(.fencePageCountExceedsLimit(advertised: 2, limit: 1)) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [invalidSlot],
                operationRoots: []
            )
        }
    }

    func testCoveredComponentAndOperationMemberBoundsWinBeforeDigestValidation() throws {
        let fixture = try RedactionReplacementFixture(bounds: .init(
            maximumLogicalSlotCount: 8,
            maximumFencePageCount: 8,
            maximumCoveredComponentCount: 1,
            maximumOperationMemberCount: 1
        ))
        let pages = fixture.pages()
        let slot = fixture.replacementSlot(
            fence: fixture.fence(pages: pages),
            pages: pages
        )

        assertError(.coveredComponentCountExceedsLimit(advertised: 2, limit: 1)) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baseline(for: [slot]),
                slots: [slot],
                operationRoots: []
            )
        }

        assertError(.operationMemberCountExceedsLimit(advertised: 2, limit: 1)) {
            let oversized = CloudKitOperationLogicalMemberRoot(
                accountGeneration: 7,
                namespaceDigest: fixture.namespaceDigest,
                operationDigest: fixture.operationDigest,
                memberCount: 2,
                memberRootDigest: "not-a-digest",
                memberSlotDigests: []
            )
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baseline(for: []),
                slots: [],
                operationRoots: [oversized]
            )
        }
    }

    func testDescriptionsAndDebugDescriptionsRemainContentFree() throws {
        let secretPayload = "private-entry-body-7e95"
        let secretLogicalIdentifier = String(repeating: "a", count: 64)
        let fixture = try RedactionReplacementFixture(slotSeed: secretLogicalIdentifier)
        let result = try fixture.verifier.verifyFreshRestore(
            baseline: fixture.baseline(for: [fixture.replacementSlot()]),
            slots: [fixture.replacementSlot()],
            operationRoots: []
        )
        let slot = fixture.replacementSlot()
        let replacement = try XCTUnwrap(slot.replacement)
        let values: [Any] = [
            fixture.bounds,
            fixture.verifier,
            fixture.baseline(for: [slot]),
            fixture.original(),
            fixture.manifest(),
            fixture.fence(),
            fixture.page(ordinal: 0),
            fixture.stub(),
            replacement,
            slot,
            fixture.operationRoot(for: [slot]),
            result,
            CloudKitRedactionReplacementError.namespaceMismatch,
            CloudKitRedactionReplacementError.redactedStubContainsContent(
                advertisedByteCount: 9
            ),
        ]
        let rendered = values.flatMap {
            [String(describing: $0), String(reflecting: $0)]
        }
        let forbidden = [
            secretPayload,
            secretLogicalIdentifier,
            fixture.slotDigest,
            fixture.entryDigest,
            fixture.namespaceDigest,
            fixture.operationDigest,
            fixture.envelopeDigest,
            fixture.chunkManifestDigest,
            fixture.manifestDigest,
            fixture.stubDigest,
            fixture.fenceDigest,
            result.logicalSlotRootDigest,
        ]

        for value in rendered {
            for secret in forbidden {
                XCTAssertFalse(value.contains(secret))
            }
        }
    }

    func testWellFormedTamperedCanonicalManifestFenceAndStubDigestsFailClosed() throws {
        let fixture = try RedactionReplacementFixture()
        let tampered = fixture.manifest(
            manifestDigest: fixture.digest("well-formed-but-wrong-manifest")
        )

        assertError(.invalidRedactionManifest) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(manifest: tampered)],
                operationRoots: []
            )
        }
        assertError(.invalidPurgeFence) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(fence: fixture.fence(
                    fenceDigest: fixture.digest("well-formed-but-wrong-fence")
                ))],
                operationRoots: []
            )
        }
        assertError(.invalidRedactedStub) {
            _ = try fixture.verifier.verifyFreshRestore(
                baseline: fixture.baselineForReplacement(),
                slots: [fixture.replacementSlot(stub: fixture.stub(
                    stubDigest: fixture.digest("well-formed-but-wrong-stub")
                ))],
                operationRoots: []
            )
        }
    }

    private func assertError(
        _ expected: CloudKitRedactionReplacementError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertEqual(
                error as? CloudKitRedactionReplacementError,
                expected,
                file: file,
                line: line
            )
        }
    }
}

private struct RedactionReplacementFixture {
    let bounds: CloudKitRedactionReplacementBounds
    let verifier: CloudKitRedactionReplacementVerifier
    let accountGeneration: UInt64 = 7
    let namespaceDigest: String
    let slotDigest: String
    let entryDigest: String
    let operationDigest: String
    let envelopeDigest: String
    let chunkManifestDigest: String
    let manifestDigest: String
    let stubDigest: String
    let fenceDigest: String

    init(
        bounds: CloudKitRedactionReplacementBounds = .init(
            maximumLogicalSlotCount: 64,
            maximumFencePageCount: 16,
            maximumCoveredComponentCount: 128,
            maximumOperationMemberCount: 64
        ),
        slotSeed: String = "slot"
    ) throws {
        self.bounds = bounds
        verifier = CloudKitRedactionReplacementVerifier(bounds: bounds)
        let namespace = Self.digest("namespace")
        let slot = Self.digest(slotSeed)
        let entry = Self.digest("entry")
        let operation = Self.digest("operation")
        let envelope = Self.digest("envelope")
        let chunk = Self.digest("chunk-manifest")
        let fence = CloudKitRedactionReplacementVerifier.purgeFenceDigest(
            namespaceDigest: namespace,
            entryDigest: entry
        )
        let stub = CloudKitRedactionReplacementVerifier.redactedStubDigest(
            namespaceDigest: namespace,
            logicalSlotDigest: slot,
            entryDigest: entry,
            operationDigest: operation,
            purgeFenceDigest: fence,
            contentByteCount: 0
        )
        namespaceDigest = namespace
        slotDigest = slot
        entryDigest = entry
        operationDigest = operation
        envelopeDigest = envelope
        chunkManifestDigest = chunk
        fenceDigest = fence
        stubDigest = stub
        manifestDigest = CloudKitRedactionReplacementVerifier
            .redactionManifestDigest(
                namespaceDigest: namespace,
                logicalSlotDigest: slot,
                entryDigest: entry,
                operationDigest: operation,
                originalEnvelopeDigest: envelope,
                originalChunkManifestDigest: chunk,
                replacementStubDigest: stub,
                purgeFenceDigest: fence
            )
    }

    var originalSlot: CloudKitLogicalSlotEvidence { originalSlot() }

    func originalSlot(suffix: String = "") -> CloudKitLogicalSlotEvidence {
        let values = derived(suffix: suffix)
        return CloudKitLogicalSlotEvidence(
            logicalSlotDigest: values.slot,
            entryDigest: values.entry,
            operationDigest: operationDigest,
            expectedOriginalEnvelopeDigest: values.envelope,
            expectedOriginalChunkManifestDigest: values.chunk,
            originalEnvelope: original(suffix: suffix),
            replacement: nil
        )
    }

    func replacementSlot(
        suffix: String = "",
        manifest suppliedManifest: CloudKitRedactionManifestEvidence? = nil,
        useDefaultManifest: Bool = true,
        fence suppliedFence: CloudKitPurgeFenceEvidence? = nil,
        useDefaultFence: Bool = true,
        stub suppliedStub: CloudKitRedactedEventStubEvidence? = nil,
        useDefaultStub: Bool = true,
        pages suppliedPages: [CloudKitPurgeFencePageEvidence]? = nil
    ) -> CloudKitLogicalSlotEvidence {
        let values = derived(suffix: suffix)
        let selectedPages = suppliedPages ?? pages(suffix: suffix)
        let selectedManifest = useDefaultManifest
            ? (suppliedManifest ?? manifest(suffix: suffix))
            : suppliedManifest
        let selectedFence = useDefaultFence
            ? (suppliedFence ?? fence(suffix: suffix, pages: selectedPages))
            : suppliedFence
        let selectedStub = useDefaultStub
            ? (suppliedStub ?? stub(suffix: suffix))
            : suppliedStub
        return CloudKitLogicalSlotEvidence(
            logicalSlotDigest: values.slot,
            entryDigest: values.entry,
            operationDigest: operationDigest,
            expectedOriginalEnvelopeDigest: values.envelope,
            expectedOriginalChunkManifestDigest: values.chunk,
            originalEnvelope: nil,
            replacement: CloudKitRedactionReplacementEvidence(
                manifest: selectedManifest,
                purgeFence: selectedFence,
                purgeFencePages: selectedPages,
                stub: selectedStub
            )
        )
    }

    func replacementSlot(
        manifest: CloudKitRedactionManifestEvidence?
    ) -> CloudKitLogicalSlotEvidence {
        replacementSlot(manifest: manifest, useDefaultManifest: false)
    }

    func replacementSlot(
        fence: CloudKitPurgeFenceEvidence?
    ) -> CloudKitLogicalSlotEvidence {
        replacementSlot(fence: fence, useDefaultFence: false)
    }

    func replacementSlot(
        stub: CloudKitRedactedEventStubEvidence?
    ) -> CloudKitLogicalSlotEvidence {
        replacementSlot(stub: stub, useDefaultStub: false)
    }

    func original(
        suffix: String = "",
        isValid: Bool = true
    ) -> CloudKitOriginalEnvelopeEvidence {
        let values = derived(suffix: suffix)
        return CloudKitOriginalEnvelopeEvidence(
            accountGeneration: accountGeneration,
            namespaceDigest: namespaceDigest,
            logicalSlotDigest: values.slot,
            entryDigest: values.entry,
            operationDigest: operationDigest,
            envelopeDigest: values.envelope,
            chunkManifestDigest: values.chunk,
            isValid: isValid
        )
    }

    func manifest(
        suffix: String = "",
        fenceDigest suppliedFenceDigest: String? = nil,
        manifestDigest suppliedManifestDigest: String? = nil,
        isAcknowledged: Bool = true,
        isValid: Bool = true
    ) -> CloudKitRedactionManifestEvidence {
        let values = derived(suffix: suffix)
        let selectedFenceDigest = suppliedFenceDigest ?? values.fence
        let selectedManifestDigest = suppliedManifestDigest
            ?? CloudKitRedactionReplacementVerifier.redactionManifestDigest(
                namespaceDigest: namespaceDigest,
                logicalSlotDigest: values.slot,
                entryDigest: values.entry,
                operationDigest: operationDigest,
                originalEnvelopeDigest: values.envelope,
                originalChunkManifestDigest: values.chunk,
                replacementStubDigest: values.stub,
                purgeFenceDigest: selectedFenceDigest
            )
        return CloudKitRedactionManifestEvidence(
            accountGeneration: accountGeneration,
            namespaceDigest: namespaceDigest,
            logicalSlotDigest: values.slot,
            entryDigest: values.entry,
            operationDigest: operationDigest,
            originalEnvelopeDigest: values.envelope,
            originalChunkManifestDigest: values.chunk,
            manifestDigest: selectedManifestDigest,
            replacementStubDigest: values.stub,
            purgeFenceDigest: selectedFenceDigest,
            isAcknowledged: isAcknowledged,
            isValid: isValid
        )
    }

    func fence(
        suffix: String = "",
        entryDigest suppliedEntryDigest: String? = nil,
        fenceDigest suppliedFenceDigest: String? = nil,
        isAcknowledged: Bool = true,
        isValid: Bool = true,
        pages suppliedPages: [CloudKitPurgeFencePageEvidence]? = nil
    ) -> CloudKitPurgeFenceEvidence {
        let values = derived(suffix: suffix)
        let selectedPages = suppliedPages ?? pages(suffix: suffix)
        let selectedEntryDigest = suppliedEntryDigest ?? values.entry
        let selectedFenceDigest = suppliedFenceDigest
            ?? CloudKitRedactionReplacementVerifier.purgeFenceDigest(
                namespaceDigest: namespaceDigest,
                entryDigest: selectedEntryDigest
            )
        return CloudKitPurgeFenceEvidence(
            accountGeneration: accountGeneration,
            namespaceDigest: namespaceDigest,
            entryDigest: selectedEntryDigest,
            fenceDigest: selectedFenceDigest,
            declaredPageCount: selectedPages.count,
            declaredCoveredComponentCount: selectedPages.reduce(0) {
                $0 + $1.declaredCoveredComponentCount
            },
            pageContentRootDigest:
                CloudKitRedactionReplacementVerifier.pageContentRootDigest(
                    selectedPages.map(\.pageContentDigest)
                ),
            isAcknowledged: isAcknowledged,
            isValid: isValid
        )
    }

    func pages(suffix: String = "") -> [CloudKitPurgeFencePageEvidence] {
        let values = derived(suffix: suffix)
        return [
            page(
                suffix: suffix,
                ordinal: 0,
                coveredComponentDigests: [values.envelope]
            ),
            page(
                suffix: suffix,
                ordinal: 1,
                coveredComponentDigests: [values.chunk]
            ),
        ]
    }

    func page(
        suffix: String = "",
        ordinal: Int,
        namespaceDigest suppliedNamespaceDigest: String? = nil,
        coveredComponentDigests suppliedDigests: [String]? = nil,
        isAcknowledged: Bool = true,
        isValid: Bool = true
    ) -> CloudKitPurgeFencePageEvidence {
        let values = derived(suffix: suffix)
        let covered = suppliedDigests ?? (ordinal == 0
            ? [values.envelope]
            : [values.chunk])
        return CloudKitPurgeFencePageEvidence(
            accountGeneration: accountGeneration,
            namespaceDigest: suppliedNamespaceDigest ?? namespaceDigest,
            entryDigest: values.entry,
            fenceDigest: values.fence,
            ordinal: ordinal,
            declaredPageCount: 2,
            declaredCoveredComponentCount: covered.count,
            coveredComponentDigests: covered,
            pageContentDigest:
                CloudKitRedactionReplacementVerifier.pageContentDigest(
                    fenceDigest: values.fence,
                    ordinal: ordinal,
                    pageCount: 2,
                    coveredComponentDigests: covered
                ),
            isAcknowledged: isAcknowledged,
            isValid: isValid
        )
    }

    func stub(
        suffix: String = "",
        accountGeneration suppliedAccountGeneration: UInt64? = nil,
        stubDigest suppliedStubDigest: String? = nil,
        contentByteCount: Int = 0,
        isAcknowledged: Bool = true,
        isValid: Bool = true
    ) -> CloudKitRedactedEventStubEvidence {
        let values = derived(suffix: suffix)
        let selectedStubDigest = suppliedStubDigest
            ?? CloudKitRedactionReplacementVerifier.redactedStubDigest(
                namespaceDigest: namespaceDigest,
                logicalSlotDigest: values.slot,
                entryDigest: values.entry,
                operationDigest: operationDigest,
                purgeFenceDigest: values.fence,
                contentByteCount: contentByteCount
            )
        return CloudKitRedactedEventStubEvidence(
            accountGeneration: suppliedAccountGeneration ?? accountGeneration,
            namespaceDigest: namespaceDigest,
            logicalSlotDigest: values.slot,
            entryDigest: values.entry,
            operationDigest: operationDigest,
            purgeFenceDigest: values.fence,
            stubDigest: selectedStubDigest,
            contentByteCount: contentByteCount,
            isAcknowledged: isAcknowledged,
            isValid: isValid
        )
    }

    func baseline(
        for slots: [CloudKitLogicalSlotEvidence]
    ) -> CloudKitBaselineLogicalSlotRoot {
        CloudKitBaselineLogicalSlotRoot(
            accountGeneration: accountGeneration,
            namespaceDigest: namespaceDigest,
            logicalSlotCount: slots.count,
            logicalSlotRootDigest:
                CloudKitRedactionReplacementVerifier.logicalSlotRootDigest(
                    slots.map(\.logicalSlotDigest)
                )
        )
    }

    func baselineForReplacement() -> CloudKitBaselineLogicalSlotRoot {
        baseline(for: [replacementSlot()])
    }

    func operationRoot(
        for slots: [CloudKitLogicalSlotEvidence],
        operationDigest suppliedOperationDigest: String? = nil,
        memberRootDigest suppliedRootDigest: String? = nil
    ) -> CloudKitOperationLogicalMemberRoot {
        operationRoot(
            operationDigest: suppliedOperationDigest ?? operationDigest,
            memberSlotDigests: slots.map(\.logicalSlotDigest),
            memberRootDigest: suppliedRootDigest
        )
    }

    func operationRoot(
        operationDigest suppliedOperationDigest: String? = nil,
        memberSlotDigests: [String],
        memberRootDigest suppliedRootDigest: String? = nil
    ) -> CloudKitOperationLogicalMemberRoot {
        CloudKitOperationLogicalMemberRoot(
            accountGeneration: accountGeneration,
            namespaceDigest: namespaceDigest,
            operationDigest: suppliedOperationDigest ?? operationDigest,
            memberCount: memberSlotDigests.count,
            memberRootDigest: suppliedRootDigest
                ?? CloudKitRedactionReplacementVerifier.operationMemberRootDigest(
                    memberSlotDigests
                ),
            memberSlotDigests: memberSlotDigests
        )
    }

    func digest(_ value: String) -> String { Self.digest(value) }

    private func derived(suffix: String) -> (
        slot: String,
        entry: String,
        envelope: String,
        chunk: String,
        manifest: String,
        stub: String,
        fence: String
    ) {
        if suffix.isEmpty {
            return (
                slotDigest, entryDigest, envelopeDigest, chunkManifestDigest,
                manifestDigest, stubDigest, fenceDigest
            )
        }
        let slot = Self.digest("slot\(suffix)")
        let entry = Self.digest("entry\(suffix)")
        let envelope = Self.digest("envelope\(suffix)")
        let chunk = Self.digest("chunk\(suffix)")
        let fence = CloudKitRedactionReplacementVerifier.purgeFenceDigest(
            namespaceDigest: namespaceDigest,
            entryDigest: entry
        )
        let stub = CloudKitRedactionReplacementVerifier.redactedStubDigest(
            namespaceDigest: namespaceDigest,
            logicalSlotDigest: slot,
            entryDigest: entry,
            operationDigest: operationDigest,
            purgeFenceDigest: fence,
            contentByteCount: 0
        )
        let manifest = CloudKitRedactionReplacementVerifier
            .redactionManifestDigest(
                namespaceDigest: namespaceDigest,
                logicalSlotDigest: slot,
                entryDigest: entry,
                operationDigest: operationDigest,
                originalEnvelopeDigest: envelope,
                originalChunkManifestDigest: chunk,
                replacementStubDigest: stub,
                purgeFenceDigest: fence
            )
        return (slot, entry, envelope, chunk, manifest, stub, fence)
    }

    private static func digest(_ value: String) -> String {
        var state = UInt64(0xcbf29ce484222325)
        for byte in value.utf8 {
            state ^= UInt64(byte)
            state &*= 0x100000001b3
        }
        return (0..<4).map { offset in
            String(format: "%016llx", state &+ UInt64(offset))
        }.joined()
    }
}
