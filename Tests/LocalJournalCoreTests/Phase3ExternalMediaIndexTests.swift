import XCTest
@testable import LocalJournalCore

private final class ExternalIndexAsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock { () -> Bool in
                guard !isOpen else { return true }
                self.continuation = continuation
                return false
            }
            if resumeImmediately {
                continuation.resume()
            }
        }
    }

    func open() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            isOpen = true
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume()
    }
}

final class Phase3ExternalMediaIndexTests: XCTestCase {
    func testUnchangedFilesReuseHashesAndFullScanRemovesDeletedCandidate() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeMediaFiles(count: 3, root: root)
        let index = ExternalMediaIndex()

        let first = try index.scanIncrementally(root: root)
        XCTAssertEqual(first.candidates.count, 3)
        XCTAssertEqual(first.hashedCandidateCount, 3)
        XCTAssertEqual(first.reusedCandidateCount, 0)

        let second = try index.scanIncrementally(root: root)
        XCTAssertEqual(second.candidates.count, 3)
        XCTAssertEqual(second.hashedCandidateCount, 0)
        XCTAssertEqual(second.reusedCandidateCount, 3)

        try FileManager.default.removeItem(at: root.appendingPathComponent("IMG_1.jpg"))
        let third = try index.scanIncrementally(root: root)
        XCTAssertEqual(third.candidates.count, 2)
        XCTAssertEqual(third.reusedCandidateCount, 2)
        XCTAssertFalse(third.candidates.contains { $0.url.lastPathComponent == "IMG_1.jpg" })
    }

    func testSameSizeRewriteWithRestoredMTimeInvalidatesIncrementalCache() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeMediaFiles(count: 1, root: root)
        let index = ExternalMediaIndex()
        let first = try index.scanIncrementally(root: root)
        let originalHash = try XCTUnwrap(first.candidates.first?.mediaRef.externalContentHash)
        let url = root.appendingPathComponent("IMG_0.jpg")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let modificationDate = try XCTUnwrap(attributes[.modificationDate] as? Date)

        try Data(repeating: 0x7F, count: 4_096).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: modificationDate],
            ofItemAtPath: url.path
        )
        let second = try index.scanIncrementally(root: root)

        XCTAssertEqual(second.hashedCandidateCount, 1)
        XCTAssertEqual(second.reusedCandidateCount, 0)
        XCTAssertNotEqual(second.candidates.first?.mediaRef.externalContentHash, originalHash)
    }

    func testCancellationBeforeEnumerationPublishesNoPartialCache() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeMediaFiles(count: 3, root: root)
        let index = ExternalMediaIndex()
        let gate = ExternalIndexAsyncGate()
        let task = Task.detached {
            await gate.wait()
            return try index.scanIncrementally(root: root)
        }
        task.cancel()
        gate.open()

        do {
            _ = try await task.value
            XCTFail("A pre-cancelled scan unexpectedly completed.")
        } catch is CancellationError {
            // Expected.
        }

        let retry = try index.scanIncrementally(root: root)
        XCTAssertEqual(retry.candidates.count, 3)
        XCTAssertEqual(
            retry.hashedCandidateCount,
            3,
            "A cancelled scan must not publish a partially built cache."
        )
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournal-Phase3ExternalIndex-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        return root
    }

    private func writeMediaFiles(count: Int, root: URL) throws {
        for index in 0..<count {
            try Data(repeating: UInt8(index + 1), count: 4_096).write(
                to: root.appendingPathComponent("IMG_\(index).jpg")
            )
        }
    }
}
