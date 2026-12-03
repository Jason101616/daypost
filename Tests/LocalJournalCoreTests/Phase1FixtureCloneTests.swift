import Foundation
import XCTest
@_spi(LocalJournalUITestFixture) import LocalJournalUITestFixtureSupport
@testable import LocalJournalCore

final class Phase1FixtureCloneTests: XCTestCase {
    func testExclusiveCloneCopiesIntoAbsentDestination() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        try JournalFixtureClone.copyExclusively(
            from: fixture.source,
            to: fixture.destination
        )

        XCTAssertEqual(
            try String(
                contentsOf: fixture.destination.appendingPathComponent("source.txt"),
                encoding: .utf8
            ),
            "source"
        )
    }

    func testExclusiveCloneDoesNotDeletePreexistingDestination() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.createDirectory(
            at: fixture.destination,
            withIntermediateDirectories: false
        )
        let sentinel = fixture.destination.appendingPathComponent("sentinel.txt")
        try Data("owned elsewhere".utf8).write(to: sentinel)

        XCTAssertThrowsError(
            try JournalFixtureClone.copyExclusively(
                from: fixture.source,
                to: fixture.destination
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalFixtureCloneError,
                .destinationAlreadyExists
            )
        }
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("owned elsewhere".utf8))
    }

    func testExclusiveCloneTreatsBrokenSymlinkAsExisting() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.createSymbolicLink(
            at: fixture.destination,
            withDestinationURL: fixture.root.appendingPathComponent("missing")
        )

        XCTAssertThrowsError(
            try JournalFixtureClone.copyExclusively(
                from: fixture.source,
                to: fixture.destination
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalFixtureCloneError,
                .destinationAlreadyExists
            )
        }
        let destination = try FileManager.default.destinationOfSymbolicLink(
            atPath: fixture.destination.path
        )
        XCTAssertEqual(destination, fixture.root.appendingPathComponent("missing").path)
    }

    private func makeFixture() throws -> (
        root: URL,
        source: URL,
        destination: URL
    ) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalFixtureClone-\(UUID().uuidString)",
            isDirectory: true
        )
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(
            at: source,
            withIntermediateDirectories: true
        )
        try Data("source".utf8).write(
            to: source.appendingPathComponent("source.txt")
        )
        return (root, source, destination)
    }
}
