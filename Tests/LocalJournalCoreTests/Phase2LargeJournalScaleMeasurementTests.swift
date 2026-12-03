import Darwin
import XCTest
@testable import LocalJournalCore

/// Opt-in measurement of the shipping file reader at journal sizes the
/// automated suite never reaches. It records numbers; it does not gate a
/// budget. Run with `LOCALJOURNAL_SCALE_MEASURE=1 swift test --filter
/// Phase2LargeJournalScaleMeasurementTests`.
///
/// Scope: `FileJournalRepository(rootURL:)` (the read-only compatibility
/// reader over `JournalPersistence.snapshot()`), local APFS, warm OS file
/// cache, no iCloud, no branch log, no writer lock. Entry bodies and sidecars
/// are synthetic. Mac host, not an iPhone.
final class Phase2LargeJournalScaleMeasurementTests: XCTestCase {
    private struct Scenario {
        var name: String
        var entryCount: Int
        var bodyBytes: Int
        var mediaRefsPerEntry: Int
    }

    func testMeasureLargeJournalSnapshots() async throws {
        // Return instead of XCTSkip so a full run reports no skipped tests.
        guard ProcessInfo.processInfo.environment["LOCALJOURNAL_SCALE_MEASURE"] == "1" else {
            return
        }
        let scenarios = [
            Scenario(name: "10k text entries", entryCount: 10_000, bodyBytes: 1_500, mediaRefsPerEntry: 0),
            Scenario(name: "10k entries x 4 media refs", entryCount: 10_000, bodyBytes: 1_500, mediaRefsPerEntry: 4),
            Scenario(name: "3650 entries x 56 media refs (10y travel)", entryCount: 3_650, bodyBytes: 1_500, mediaRefsPerEntry: 56),
        ]
        for scenario in scenarios {
            try await measure(scenario)
        }
    }

    private func measure(_ scenario: Scenario) async throws {
        let built = try makeFixture(scenario)
        defer { try? FileManager.default.removeItem(at: built.root) }

        let rssBefore = residentBytes()
        let coldStart = ContinuousClock.now
        let repository = FileJournalRepository(rootURL: built.root)
        var snapshot: JournalSnapshot? = try await repository.snapshot()
        let cold = coldStart.duration(to: .now)
        let rssAfter = residentBytes()
        XCTAssertEqual(snapshot?.active.count, scenario.entryCount)
        XCTAssertTrue(snapshot?.issues.isEmpty ?? false)

        var warm: [Duration] = []
        for _ in 0..<5 {
            let started = ContinuousClock.now
            let again = try await repository.snapshot()
            warm.append(started.duration(to: .now))
            XCTAssertEqual(again.active.count, scenario.entryCount)
        }
        warm.sort()

        let probeID = try XCTUnwrap(snapshot?.active[scenario.entryCount / 2].id)
        var singleFetch: [Duration] = []
        for _ in 0..<3 {
            let started = ContinuousClock.now
            _ = try await repository.entry(id: probeID)
            singleFetch.append(started.duration(to: .now))
        }
        singleFetch.sort()
        snapshot = nil

        func ms(_ d: Duration) -> String {
            let c = d.components
            return String(format: "%.0f", Double(c.seconds) * 1_000 + Double(c.attoseconds) / 1e15)
        }
        let mib = { (bytes: UInt64) in String(format: "%.1f", Double(bytes) / 1_048_576) }
        print("""
        SCALE_RESULT [\(scenario.name)] entries=\(scenario.entryCount) \
        md=\(mib(built.markdownBytes))MiB sidecar=\(mib(built.sidecarBytes))MiB \
        coldSnapshotMs=\(ms(cold)) warmSnapshotMedianMs=\(ms(warm[warm.count / 2])) \
        warmSnapshotMaxMs=\(ms(warm.last!)) singleEntryFetchMedianMs=\(ms(singleFetch[1])) \
        rssGrowthMiB=\(mib(rssAfter > rssBefore ? rssAfter - rssBefore : 0))
        """)
    }

    private func makeFixture(_ scenario: Scenario) throws -> (root: URL, markdownBytes: UInt64, sidecarBytes: UInt64) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournal-ScaleMeasure-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        let entriesRoot = root.appendingPathComponent("entries", isDirectory: true)
        try FileManager.default.createDirectory(at: entriesRoot, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let body = Data(String(repeating: "x", count: scenario.bodyBytes).utf8)
        let base = Date(timeIntervalSince1970: 1_752_192_000)
        var markdownBytes: UInt64 = 0
        var sidecarBytes: UInt64 = 0
        var createdDirectories = Set<String>()

        for index in 0..<scenario.entryCount {
            // One entry per calendar day, walking backwards from 2026-07-11.
            let day = Calendar(identifier: .gregorian).date(byAdding: .day, value: -index, to: base) ?? base
            let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: day)
            let dateString = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
            let directory = entriesRoot
                .appendingPathComponent(String(format: "%04d", parts.year!), isDirectory: true)
                .appendingPathComponent(String(format: "%02d", parts.month!), isDirectory: true)
            if createdDirectories.insert(directory.path).inserted {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let basename = "\(dateString)-12000000-\(String(format: "%08X", index))"

            var refs: [MediaRef] = []
            refs.reserveCapacity(scenario.mediaRefsPerEntry)
            for refIndex in 0..<scenario.mediaRefsPerEntry {
                let localID = "\(UUID().uuidString)/L0/001"
                refs.append(
                    MediaRef(
                        localIdentifier: localID,
                        originDeviceID: "scale-device",
                        creationDate: day,
                        mediaType: refIndex % 12 == 0 ? .video : .photo,
                        duration: refIndex % 12 == 0 ? 14.5 : nil,
                        filename: "IMG_\(index)_\(refIndex).HEIC",
                        pixelWidth: 4032,
                        pixelHeight: 3024,
                        latitude: 35.0116,
                        longitude: 135.7681,
                        availabilityStatus: .localOriginal,
                        availabilityUpdatedAt: day,
                        deviceIdentifiers: [
                            "scale-device": MediaDeviceIdentifier(
                                localIdentifier: localID,
                                displayName: "iPhone",
                                lastSeenAt: day
                            )
                        ],
                        availabilityByDevice: [
                            "scale-device": MediaAvailabilityResult(
                                status: .localOriginal,
                                checkedAt: day
                            )
                        ]
                    )
                )
            }
            let sidecar = JournalSidecar(
                schemaVersion: 2,
                entryID: basename,
                date: dateString,
                title: "Entry \(index)",
                mediaRefs: refs,
                lastEditedDevice: "scale-fixture",
                updatedAt: day
            )
            let encoded = try encoder.encode(sidecar)
            try body.write(to: directory.appendingPathComponent("\(basename).md"))
            try encoded.write(to: directory.appendingPathComponent("\(basename).json"))
            markdownBytes += UInt64(body.count)
            sidecarBytes += UInt64(encoded.count)
        }
        return (root, markdownBytes, sidecarBytes)
    }

    private func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }
}
