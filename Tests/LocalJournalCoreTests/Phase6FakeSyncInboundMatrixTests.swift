import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class Phase6FakeSyncInboundMatrixTests: XCTestCase {
    func testDuplicateAndStalePagesDoNotMutateCommittedState() throws {
        let fixture = try Fixture()
        var reducer = fixture.reducer()
        let request = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 0, currentAccountGeneration: fixture.generation)
        )
        var transport = JournalFakeSyncTransport(
            steps: [],
            inboundSteps: [
                .init(outcome: .page(fixture.page(
                    id: "page-0",
                    requestToken: nil,
                    nextToken: nil,
                    moreComing: false,
                    records: [fixture.record("record-a", digest: "a")]
                )))
            ]
        )
        let result = try XCTUnwrap(transport.fetch(request))
        XCTAssertEqual(
            reducer.handle(
                result,
                currentTick: 0,
                currentAccountGeneration: fixture.generation
            ),
            .pageCommitted(moreComing: false)
        )
        let committed = reducer

        XCTAssertEqual(
            reducer.handle(
                result,
                currentTick: 1,
                currentAccountGeneration: fixture.generation
            ),
            .duplicatePage
        )
        XCTAssertEqual(reducer, committed)

        let stale = JournalFakeInboundFetchResult(
            requestToken: request.requestToken,
            callbackAccountGeneration: request.accountGeneration,
            attempt: request.attempt,
            leaseToken: request.leaseToken,
            outcome: .page(fixture.page(
                id: "stale-page",
                requestToken: nil,
                nextToken: nil,
                moreComing: false,
                records: [fixture.record("record-stale", digest: "b")]
            ))
        )
        XCTAssertEqual(
            reducer.handle(
                stale,
                currentTick: 1,
                currentAccountGeneration: fixture.generation
            ),
            .rejectedStalePage
        )
        XCTAssertEqual(reducer, committed)
        XCTAssertEqual(reducer.localCommitWitness, fixture.localCommit)
    }

    func testReorderedPageIsRejectedUntilItsPredecessorTokenCommits() throws {
        let fixture = try Fixture()
        var reducer = fixture.reducer()
        let firstRequest = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 0, currentAccountGeneration: fixture.generation)
        )
        var transport = JournalFakeSyncTransport(
            steps: [],
            inboundSteps: [
                .init(outcome: .page(fixture.page(
                    id: "page-1-early",
                    requestToken: "token-1",
                    nextToken: nil,
                    moreComing: false,
                    records: [fixture.record("record-b", digest: "b")]
                ))),
                .init(outcome: .page(fixture.page(
                    id: "page-0",
                    requestToken: nil,
                    nextToken: "token-1",
                    moreComing: true,
                    records: [fixture.record("record-a", digest: "a")]
                ))),
                .init(outcome: .page(fixture.page(
                    id: "page-1",
                    requestToken: "token-1",
                    nextToken: nil,
                    moreComing: false,
                    records: [fixture.record("record-b", digest: "b")]
                ))),
            ]
        )

        XCTAssertEqual(
            reducer.handle(
                try XCTUnwrap(transport.fetch(firstRequest)),
                currentTick: 0,
                currentAccountGeneration: fixture.generation
            ),
            .rejectedRequestBinding
        )
        XCTAssertEqual(reducer.acceptedPageCount, 0)
        XCTAssertTrue(reducer.durableInboxRecordNames.isEmpty)

        XCTAssertEqual(
            reducer.handle(
                try XCTUnwrap(transport.fetch(firstRequest)),
                currentTick: 0,
                currentAccountGeneration: fixture.generation
            ),
            .pageCommitted(moreComing: true)
        )
        let secondRequest = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 1, currentAccountGeneration: fixture.generation)
        )
        XCTAssertEqual(secondRequest.requestToken, "token-1")
        XCTAssertEqual(
            reducer.handle(
                try XCTUnwrap(transport.fetch(secondRequest)),
                currentTick: 1,
                currentAccountGeneration: fixture.generation
            ),
            .pageCommitted(moreComing: false)
        )
        XCTAssertEqual(reducer.durableInboxRecordNames, ["record-a", "record-b"])
        XCTAssertEqual(reducer.appliedRecordNames, ["record-a", "record-b"])
    }

    func testMultiplePagesRespectMoreComingAndCommitOrdering() throws {
        let fixture = try Fixture()
        var reducer = fixture.reducer()
        var transport = JournalFakeSyncTransport(
            steps: [],
            inboundSteps: [
                .init(outcome: .page(fixture.page(
                    id: "page-0",
                    requestToken: nil,
                    nextToken: "token-1",
                    moreComing: true,
                    records: [
                        fixture.record("record-z", digest: "f"),
                        fixture.record("record-a", digest: "a"),
                    ]
                ))),
                .init(outcome: .page(fixture.page(
                    id: "page-1",
                    requestToken: "token-1",
                    nextToken: nil,
                    moreComing: false,
                    records: [fixture.record("record-m", digest: "c")]
                ))),
            ]
        )

        let first = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 3, currentAccountGeneration: fixture.generation)
        )
        XCTAssertEqual(
            reducer.handle(
                try XCTUnwrap(transport.fetch(first)),
                currentTick: 3,
                currentAccountGeneration: fixture.generation
            ),
            .pageCommitted(moreComing: true)
        )
        XCTAssertEqual(reducer.status, .moreComing)
        XCTAssertEqual(
            reducer.lastCommitOrder,
            [.durableInbox, .localApply, .engineState]
        )
        XCTAssertEqual(reducer.committedEngineState, Data("engine-page-0".utf8))

        let second = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 4, currentAccountGeneration: fixture.generation)
        )
        XCTAssertEqual(
            reducer.handle(
                try XCTUnwrap(transport.fetch(second)),
                currentTick: 4,
                currentAccountGeneration: fixture.generation
            ),
            .pageCommitted(moreComing: false)
        )
        XCTAssertEqual(reducer.status, .complete)
        XCTAssertNil(
            reducer.prepareFetch(currentTick: 5, currentAccountGeneration: fixture.generation)
        )
        XCTAssertEqual(reducer.committedEngineState, Data("engine-page-1".utf8))
        XCTAssertEqual(reducer.localCommitWitness, fixture.localCommit)
    }

    func testLostPagePersistsRetryAndRestartResumesSameToken() throws {
        let fixture = try Fixture()
        var reducer = fixture.reducer()
        var transport = JournalFakeSyncTransport(
            steps: [],
            inboundSteps: [
                .init(outcome: .dropCallback),
                .init(outcome: .page(fixture.page(
                    id: "page-after-restart",
                    requestToken: nil,
                    nextToken: nil,
                    moreComing: false,
                    records: [fixture.record("record-a", digest: "a")]
                ))),
            ]
        )
        let request = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 10, currentAccountGeneration: fixture.generation)
        )
        XCTAssertNil(transport.fetch(request))
        XCTAssertEqual(
            reducer.expireFetch(
                currentTick: 10,
                currentAccountGeneration: fixture.generation
            ),
            .retryScheduled(notBeforeTick: 11)
        )
        XCTAssertNil(
            reducer.prepareFetch(currentTick: 10, currentAccountGeneration: fixture.generation)
        )

        var restartedReducer = try JSONDecoder().decode(
            JournalFakeInboundFetchReducer.self,
            from: JSONEncoder().encode(reducer)
        )
        var restartedTransport = try JSONDecoder().decode(
            JournalFakeSyncTransport.self,
            from: JSONEncoder().encode(transport)
        )
        let retry = try XCTUnwrap(
            restartedReducer.prepareFetch(
                currentTick: 11,
                currentAccountGeneration: fixture.generation
            )
        )
        XCTAssertNil(retry.requestToken)
        XCTAssertEqual(retry.attempt, 2)
        XCTAssertEqual(
            restartedReducer.handle(
                try XCTUnwrap(restartedTransport.fetch(retry)),
                currentTick: 11,
                currentAccountGeneration: fixture.generation
            ),
            .pageCommitted(moreComing: false)
        )
        XCTAssertEqual(restartedReducer.localCommitWitness, fixture.localCommit)
    }

    func testReplayedPageIsIdempotentAndTokenRewindIsTerminal() throws {
        let fixture = try Fixture()
        var reducer = fixture.reducer()
        var transport = JournalFakeSyncTransport(
            steps: [],
            inboundSteps: [
                .init(outcome: .page(fixture.page(
                    id: "page-0",
                    requestToken: nil,
                    nextToken: "token-1",
                    moreComing: true,
                    records: [fixture.record("record-a", digest: "a")]
                ))),
                .init(outcome: .page(fixture.page(
                    id: "page-rewind",
                    requestToken: "token-1",
                    nextToken: "token-1",
                    moreComing: true,
                    records: [fixture.record("record-b", digest: "b")]
                ))),
            ]
        )
        let first = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 0, currentAccountGeneration: fixture.generation)
        )
        let firstResult = try XCTUnwrap(transport.fetch(first))
        XCTAssertEqual(
            reducer.handle(
                firstResult,
                currentTick: 0,
                currentAccountGeneration: fixture.generation
            ),
            .pageCommitted(moreComing: true)
        )
        let afterFirst = reducer
        XCTAssertEqual(
            reducer.handle(
                firstResult,
                currentTick: 1,
                currentAccountGeneration: fixture.generation
            ),
            .duplicatePage
        )
        XCTAssertEqual(reducer, afterFirst)

        let second = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 1, currentAccountGeneration: fixture.generation)
        )
        XCTAssertEqual(
            reducer.handle(
                try XCTUnwrap(transport.fetch(second)),
                currentTick: 1,
                currentAccountGeneration: fixture.generation
            ),
            .terminal(.tokenRewind)
        )
        XCTAssertEqual(reducer.status, .terminal)
        XCTAssertEqual(reducer.durableInboxRecordNames, ["record-a"])
        XCTAssertNil(
            reducer.prepareFetch(currentTick: UInt64.max, currentAccountGeneration: fixture.generation)
        )
        XCTAssertEqual(
            reducer.expireFetch(
                currentTick: UInt64.max,
                currentAccountGeneration: fixture.generation
            ),
            .terminal(.tokenRewind)
        )
        XCTAssertEqual(reducer.localCommitWitness, fixture.localCommit)
    }

    func testStaleCallbackGenerationCannotUpdateDatabaseOrStatus() throws {
        let fixture = try Fixture()
        let staleGeneration = try SyncAccountGeneration(8)
        var reducer = fixture.reducer()
        let request = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 0, currentAccountGeneration: fixture.generation)
        )
        var transport = JournalFakeSyncTransport(
            steps: [],
            inboundSteps: [
                .init(
                    outcome: .page(fixture.page(
                        id: "stale-generation",
                        requestToken: nil,
                        nextToken: nil,
                        moreComing: false,
                        records: [fixture.record("record-a", digest: "a")]
                    )),
                    callbackAccountGenerationOverride: staleGeneration
                )
            ]
        )
        let beforeCallback = reducer

        XCTAssertEqual(
            reducer.handle(
                try XCTUnwrap(transport.fetch(request)),
                currentTick: 0,
                currentAccountGeneration: fixture.generation
            ),
            .rejectedStaleGeneration
        )
        XCTAssertEqual(reducer, beforeCallback)
        XCTAssertEqual(reducer.acceptedPageCount, 0)
    }

    func testGenerationChangeBetweenFetchAndDurableApplyLeavesExactPreState() throws {
        let fixture = try Fixture()
        let changedGeneration = try SyncAccountGeneration(8)
        var reducer = fixture.reducer()
        let request = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 0, currentAccountGeneration: fixture.generation)
        )
        var transport = fixture.singlePageTransport(id: "fetch-generation-change")
        let result = try XCTUnwrap(transport.fetch(request))
        let beforeApply = reducer

        XCTAssertEqual(
            reducer.handle(
                result,
                currentTick: 0,
                currentAccountGeneration: changedGeneration
            ),
            .rejectedStaleGeneration
        )
        XCTAssertEqual(reducer, beforeApply)
        XCTAssertTrue(reducer.durableInboxRecordNames.isEmpty)
        XCTAssertNil(reducer.committedEngineState)
    }

    func testGenerationChangeBeforeEngineStateCommitRollsBackInboxAndApply() throws {
        let fixture = try Fixture()
        let changedGeneration = try SyncAccountGeneration(8)
        var reducer = fixture.reducer()
        let request = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 0, currentAccountGeneration: fixture.generation)
        )
        var transport = fixture.singlePageTransport(id: "commit-generation-change")
        let result = try XCTUnwrap(transport.fetch(request))
        let beforeTransaction = reducer

        XCTAssertEqual(
            reducer.handle(
                result,
                currentTick: 0,
                currentAccountGeneration: fixture.generation,
                generationBeforeStateCommit: changedGeneration
            ),
            .rejectedStaleGeneration
        )
        XCTAssertEqual(reducer, beforeTransaction)
        XCTAssertTrue(reducer.lastCommitOrder.isEmpty)
        XCTAssertEqual(reducer.localCommitWitness, fixture.localCommit)
    }

    func testDurableInboxPrecedesApplyAndStateAcrossRestart() throws {
        let fixture = try Fixture()
        var reducer = fixture.reducer()
        let request = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 0, currentAccountGeneration: fixture.generation)
        )
        var transport = fixture.singlePageTransport(id: "ordered-commit")

        XCTAssertEqual(reducer.acceptedPageCount, 0)
        XCTAssertNil(reducer.committedEngineState)
        XCTAssertEqual(
            reducer.handle(
                try XCTUnwrap(transport.fetch(request)),
                currentTick: 0,
                currentAccountGeneration: fixture.generation
            ),
            .pageCommitted(moreComing: false)
        )
        XCTAssertEqual(
            reducer.lastCommitOrder,
            [.durableInbox, .localApply, .engineState]
        )
        XCTAssertEqual(reducer.acceptedPageCount, 1)
        XCTAssertEqual(reducer.durableInboxRecordNames, reducer.appliedRecordNames)

        let restarted = try JSONDecoder().decode(
            JournalFakeInboundFetchReducer.self,
            from: JSONEncoder().encode(reducer)
        )
        XCTAssertEqual(restarted, reducer)
        XCTAssertEqual(restarted.localCommitWitness, fixture.localCommit)
    }

    func testMisboundCallbackCannotAcknowledgeAndTerminalFaultCannotBusyLoop() throws {
        let fixture = try Fixture()
        var reducer = fixture.reducer()
        let request = try XCTUnwrap(
            reducer.prepareFetch(currentTick: 50, currentAccountGeneration: fixture.generation)
        )
        var transport = JournalFakeSyncTransport(
            steps: [],
            inboundSteps: [
                .init(
                    outcome: .page(fixture.page(
                        id: "misbound",
                        requestToken: nil,
                        nextToken: nil,
                        moreComing: false,
                        records: [fixture.record("record-a", digest: "a")]
                    )),
                    callbackLeaseTokenOverride: SyncAttemptLeaseToken(
                        UUID(uuidString: "90000000-0000-4000-8000-000000000009")!
                    )
                ),
                .init(outcome: .failure(.notAuthenticated)),
            ]
        )

        XCTAssertEqual(
            reducer.handle(
                try XCTUnwrap(transport.fetch(request)),
                currentTick: 50,
                currentAccountGeneration: fixture.generation
            ),
            .rejectedRequestBinding
        )
        XCTAssertEqual(reducer.acceptedPageCount, 0)
        XCTAssertTrue(reducer.durableInboxRecordNames.isEmpty)

        XCTAssertEqual(
            reducer.handle(
                try XCTUnwrap(transport.fetch(request)),
                currentTick: 50,
                currentAccountGeneration: fixture.generation
            ),
            .terminal(.accountActionRequired)
        )
        XCTAssertEqual(reducer.status, .terminal)
        XCTAssertNil(
            reducer.prepareFetch(currentTick: 51, currentAccountGeneration: fixture.generation)
        )
        XCTAssertEqual(
            reducer.expireFetch(
                currentTick: 51,
                currentAccountGeneration: fixture.generation
            ),
            .terminal(.accountActionRequired)
        )
        XCTAssertEqual(reducer.acceptedPageCount, 0)
        XCTAssertEqual(reducer.localCommitWitness, fixture.localCommit)
    }
}

private struct Fixture {
    let generation: SyncAccountGeneration
    let localCommit = "local-commit-witness"

    init() throws {
        generation = try SyncAccountGeneration(7)
    }

    func reducer() -> JournalFakeInboundFetchReducer {
        JournalFakeInboundFetchReducer(
            accountGeneration: generation,
            localCommitWitness: localCommit
        )
    }

    func record(_ name: String, digest character: String) -> JournalFakeInboundRecord {
        JournalFakeInboundRecord(
            opaqueRecordName: name,
            logicalDigest: String(repeating: character, count: 64),
            encodedTransport: Data("encoded-\(name)".utf8)
        )
    }

    func page(
        id: String,
        requestToken: String?,
        nextToken: String?,
        moreComing: Bool,
        records: [JournalFakeInboundRecord]
    ) -> JournalFakeInboundPage {
        JournalFakeInboundPage(
            pageID: id,
            requestToken: requestToken,
            nextToken: nextToken,
            moreComing: moreComing,
            records: records,
            engineStateSerialization: Data("engine-\(id)".utf8)
        )
    }

    func singlePageTransport(id: String) -> JournalFakeSyncTransport {
        JournalFakeSyncTransport(
            steps: [],
            inboundSteps: [
                .init(outcome: .page(page(
                    id: id,
                    requestToken: nil,
                    nextToken: nil,
                    moreComing: false,
                    records: [record("record-a", digest: "a")]
                )))
            ]
        )
    }
}
