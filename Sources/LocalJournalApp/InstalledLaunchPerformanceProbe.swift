import Foundation
import OSLog
import QuartzCore
import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

#if canImport(Darwin)
import Darwin
#endif

/// Fixed, content-free startup milestones used by the opt-in installed probe.
///
/// Keeping the vocabulary closed prevents a future caller from accidentally
/// putting a title, entry identifier, filename, or path into an Instruments
/// signpost or the machine-readable performance log.
enum InstalledStartupPhase: String, CaseIterable, Sendable {
    case launchShellVisible = "launch-shell-visible"
    case modelCreated = "model-created"
    case modelStart = "model-start"
    case rootNormalized = "root-normalized"
    case startupJournalVisible = "startup-journal-visible"
    case cloudContainerResolutionStarted = "cloud-container-resolution-started"
    case cloudContainerResolved = "cloud-container-resolved"
    case rootTransitionStarted = "root-transition-started"
    case rootTransitionCommitted = "root-transition-committed"
    case metadataQueryStarted = "metadata-query-started"
    case firstMetadataResult = "first-metadata-result"
    case timelineCatalogReadable = "timeline-catalog-readable"
    case firstOutlineApplied = "first-outline-applied"
    case firstOutlineDrawn = "first-outline-drawn"
    case firstCanonicalPairVerified = "first-canonical-pair-verified"
    case entryOpenStarted = "entry-open-started"
    case entryOpenCommitted = "entry-open-committed"
    case firstMediaPosterDrawn = "first-media-poster-drawn"
    case startupPreflightComplete = "startup-preflight-complete"
    case entriesLoaded = "entries-loaded"
    case initialSelectionReady = "initial-selection-ready"
    case backgroundWorkScheduled = "background-work-scheduled"
}

/// Anonymous, opt-in launch timing for a Release app-bundle performance gate.
///
/// The probe is disabled in ordinary launches. It records durations derived
/// from monotonic and kernel process-start wall clocks plus the current process
/// resident set, never journal content, entry identifiers, or filesystem paths.
/// The shell gate supplies an isolated journal root and can request automatic
/// process exit after the app becomes interactive, so no UI automation or
/// Accessibility authorization is involved.
@MainActor
final class InstalledLaunchPerformanceProbe {
    static let shared = InstalledLaunchPerformanceProbe()

    private let processMainEntryNanoseconds: UInt64
    private let processMainEntryWallClockNanoseconds: UInt64?
    private let processStartWallClockNanoseconds: UInt64?
    private let environment: [String: String]
    private lazy var logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.example.daypost.LocalJournal",
        category: "installed-performance"
    )
    private lazy var signposter = OSSignposter(logger: logger)
    private var startedAtNanoseconds: UInt64?
    private var firstFrameMilliseconds: Double?
    private var processStartToFirstFrameMilliseconds: Double?
    private var interactiveMilliseconds: Double?
    private var firstMediaMilliseconds: Double?
    private var journalVisibleMilliseconds: Double?
    private var didReportFirstMedia = false
    private var interactiveInterval: OSSignpostIntervalState?
    private var entryOpenInterval: OSSignpostIntervalState?
    private var entryOpenStartedAtNanoseconds: UInt64?
    private var markedStartupPhases: Set<InstalledStartupPhase> = []
    private var bufferedPreFramePhases: [BufferedStartupPhase] = []

    private struct BufferedStartupPhase {
        var phase: InstalledStartupPhase
        var milliseconds: Double
        var anonymousCount: Int?
    }

    private var isEnabled: Bool {
        environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_PROBE"] == "1"
    }

    private var scenario: String? {
        environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_SCENARIO"]
    }

    private init() {
        processMainEntryNanoseconds = DispatchTime.now().uptimeNanoseconds
        processMainEntryWallClockNanoseconds = Self.currentWallClockNanoseconds()
        environment = ProcessInfo.processInfo.environment
        processStartWallClockNanoseconds =
            environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_PROBE"] == "1"
                ? Self.currentProcessStartWallClockNanoseconds()
                : nil
        markedStartupPhases.reserveCapacity(InstalledStartupPhase.allCases.count)
        bufferedPreFramePhases.reserveCapacity(4)
    }

    func start() {
        guard isEnabled, startedAtNanoseconds == nil else { return }
        startedAtNanoseconds = processMainEntryNanoseconds
    }

    func markStartupPhase(
        _ phase: InstalledStartupPhase,
        anonymousCount: Int? = nil
    ) {
        guard isEnabled,
              markedStartupPhases.insert(phase).inserted
        else { return }
        start()
        guard let startedAtNanoseconds else { return }
        let milliseconds = elapsedMilliseconds(since: startedAtNanoseconds)
        if firstFrameMilliseconds == nil,
           phase != .launchShellVisible {
            // Do not cold-initialize OSLog or flush stdout before the first
            // frame timestamp. Keep only content-free values in memory and
            // emit them immediately after first-frame capture.
            bufferedPreFramePhases.append(
                BufferedStartupPhase(
                    phase: phase,
                    milliseconds: milliseconds,
                    anonymousCount: anonymousCount
                )
            )
            return
        }
        emitStartupPhase(
            phase,
            milliseconds: milliseconds,
            anonymousCount: anonymousCount
        )
    }

    private func emitStartupPhase(
        _ phase: InstalledStartupPhase,
        milliseconds: Double,
        anonymousCount: Int?
    ) {
        signposter.emitEvent(
            "InstalledStartupPhase",
            "phase=\(phase.rawValue, privacy: .public) latency_ms=\(milliseconds)"
        )
        logger.info(
            "installed_startup_phase phase=\(phase.rawValue, privacy: .public) latency_ms=\(milliseconds, privacy: .public)"
        )
        var line = "LOCALJOURNAL_INSTALLED_STARTUP_PHASE "
            + phase.rawValue
            + " "
            + String(milliseconds)
        if let anonymousCount {
            line += " " + String(max(0, anonymousCount))
        }
        print(line)
        fflush(stdout)
    }

    private func flushBufferedPreFramePhases() {
        let buffered = bufferedPreFramePhases
        bufferedPreFramePhases.removeAll(keepingCapacity: true)
        for item in buffered {
            emitStartupPhase(
                item.phase,
                milliseconds: item.milliseconds,
                anonymousCount: item.anonymousCount
            )
        }
    }

    func markFirstTimelineOutlineApplied(outlineCount: Int) {
        guard outlineCount > 0 else { return }
        markStartupPhase(.firstOutlineApplied, anonymousCount: outlineCount)
    }

    func markFirstTimelineOutlineDrawn() {
        markStartupPhase(.firstOutlineDrawn)
    }

    func markFirstCanonicalPairVerified(verifiedCount: Int) {
        guard verifiedCount > 0 else { return }
        markStartupPhase(
            .firstCanonicalPairVerified,
            anonymousCount: verifiedCount
        )
    }

    func markEntryOpenStarted() {
        guard isEnabled,
              entryOpenStartedAtNanoseconds == nil
        else { return }
        entryOpenStartedAtNanoseconds = DispatchTime.now().uptimeNanoseconds
        entryOpenInterval = signposter.beginInterval("InstalledEntryOpen")
        markStartupPhase(.entryOpenStarted)
    }

    /// Marks selection/presentation state commit, not the editor's first drawn
    /// frame. A later UI probe must own tap-to-editor-paint independently.
    func markEntryOpenCommitted() {
        guard isEnabled,
              entryOpenStartedAtNanoseconds != nil,
              !markedStartupPhases.contains(.entryOpenCommitted)
        else { return }
        markStartupPhase(.entryOpenCommitted)
        guard let entryOpenStartedAtNanoseconds else { return }
        let milliseconds = elapsedMilliseconds(since: entryOpenStartedAtNanoseconds)
        if let entryOpenInterval {
            signposter.endInterval(
                "InstalledEntryOpen",
                entryOpenInterval,
                "latency_ms=\(milliseconds)"
            )
            self.entryOpenInterval = nil
        }
        logger.info(
            "installed_entry_open latency_ms=\(milliseconds, privacy: .public)"
        )
        print("LOCALJOURNAL_INSTALLED_ENTRY_OPEN " + String(milliseconds))
        fflush(stdout)
    }

    func markEntryOpenAborted() {
        guard isEnabled,
              entryOpenStartedAtNanoseconds != nil
        else { return }
        if let entryOpenInterval {
            signposter.endInterval(
                "InstalledEntryOpen",
                entryOpenInterval,
                "outcome=aborted"
            )
        }
        entryOpenInterval = nil
        entryOpenStartedAtNanoseconds = nil
    }

    func prepareScenarioIfNeeded(model: JournalAppModel) {
        guard isEnabled,
              scenario == "timeline-scroll" || scenario == "first-media-thumbnail"
        else { return }
        // CFFIXED_USER_HOME isolates files, but cfprefsd can retain an older
        // local-host browse projection for the current uid. A scroll gate must
        // render the timeline explicitly instead of silently waiting in a
        // remembered Photos/Map/filter state.
        model.showJournalEntries()
        model.journalBrowseMode = .timeline
        model.entryListFilter = .all
        model.searchText = ""
        model.selectedTag = nil
    }

    func markFirstFrame() {
        guard isEnabled, firstFrameMilliseconds == nil else { return }
        start()
        guard let startedAtNanoseconds else { return }
        let firstFrameUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        let firstFrameWallClockNanoseconds = Self.currentWallClockNanoseconds()
        let milliseconds = elapsedMilliseconds(
            since: startedAtNanoseconds,
            now: firstFrameUptimeNanoseconds
        )
        firstFrameMilliseconds = milliseconds
        if let processStartWallClockNanoseconds,
           let firstFrameWallClockNanoseconds {
            processStartToFirstFrameMilliseconds = elapsedMillisecondsIfOrdered(
                since: processStartWallClockNanoseconds,
                now: firstFrameWallClockNanoseconds
            )
        }
        // Capture the first-frame timestamp before touching OSLog. Cold
        // signposter initialization must not perturb the launch it measures.
        signposter.emitEvent(
            "InstalledFirstFrame",
            "latency_ms=\(milliseconds)"
        )
        flushBufferedPreFramePhases()
        markStartupPhase(.launchShellVisible)
        interactiveInterval = signposter.beginInterval("InstalledInteractive")
        logger.info(
            "installed_first_frame latency_ms=\(milliseconds, privacy: .public)"
        )
        print(
            "LOCALJOURNAL_INSTALLED_PERFORMANCE_FIRST_FRAME_UPTIME_NS "
                + String(firstFrameUptimeNanoseconds)
        )
        fflush(stdout)
    }

    func markInteractive() {
        guard isEnabled, interactiveMilliseconds == nil else { return }
        markFirstFrame()
        guard let startedAtNanoseconds,
              let firstFrameMilliseconds
        else { return }

        let interactiveUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        let interactiveWallClockNanoseconds = Self.currentWallClockNanoseconds()
        let milliseconds = elapsedMilliseconds(
            since: startedAtNanoseconds,
            now: interactiveUptimeNanoseconds
        )
        interactiveMilliseconds = milliseconds
        if let interactiveInterval {
            signposter.endInterval(
                "InstalledInteractive",
                interactiveInterval,
                "latency_ms=\(milliseconds)"
            )
            self.interactiveInterval = nil
        }
        logger.info(
            "installed_interactive latency_ms=\(milliseconds, privacy: .public)"
        )
        print(
            "LOCALJOURNAL_INSTALLED_PERFORMANCE_INTERACTIVE_UPTIME_NS "
                + String(interactiveUptimeNanoseconds)
        )

        var payload: [String: Double] = [
            "firstFrameMs": firstFrameMilliseconds,
            "interactiveMs": milliseconds,
        ]
        if let journalVisibleMilliseconds {
            payload["journalVisibleMs"] = journalVisibleMilliseconds
        }
        if let processStartWallClockNanoseconds,
           let processMainEntryWallClockNanoseconds,
           let processStartToFirstFrameMilliseconds,
           let interactiveWallClockNanoseconds,
           let processStartToMainMilliseconds = elapsedMillisecondsIfOrdered(
               since: processStartWallClockNanoseconds,
               now: processMainEntryWallClockNanoseconds
           ),
           let processStartToInteractiveMilliseconds = elapsedMillisecondsIfOrdered(
               since: processStartWallClockNanoseconds,
               now: interactiveWallClockNanoseconds
           ) {
            payload["processStartToMainMs"] = processStartToMainMilliseconds
            payload["processStartToFirstFrameMs"] = processStartToFirstFrameMilliseconds
            payload["processStartToInteractiveMs"] = processStartToInteractiveMilliseconds
        }
        if let residentSetMiB = InstalledProcessMetrics.currentResidentSetMiB() {
            payload["residentSetMiB"] = residentSetMiB
        }
        if let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys]
        ), let json = String(data: data, encoding: .utf8) {
            print("LOCALJOURNAL_INSTALLED_PERFORMANCE_JSON \(json)")
            fflush(stdout)
        }

        if environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_AUTO_EXIT"] == "1",
           scenario != "timeline-scroll",
           scenario != "first-media-thumbnail" {
            DispatchQueue.main.async {
                fflush(stdout)
                exit(EXIT_SUCCESS)
            }
        }
        finishFirstMediaScenarioIfReady()
    }

    func markJournalContentVisible(entryCount: Int) {
        guard isEnabled,
              entryCount > 0,
              journalVisibleMilliseconds == nil
        else { return }
        start()
        guard let startedAtNanoseconds else { return }
        let milliseconds = elapsedMilliseconds(since: startedAtNanoseconds)
        journalVisibleMilliseconds = milliseconds
        markFirstTimelineOutlineApplied(outlineCount: entryCount)
        logger.info(
            "installed_journal_visible latency_ms=\(milliseconds, privacy: .public) entry_count=\(entryCount, privacy: .public)"
        )
        print(
            "LOCALJOURNAL_INSTALLED_JOURNAL_VISIBLE "
                + String(milliseconds)
                + " "
                + String(entryCount)
        )
        fflush(stdout)
    }

    func markFirstMediaThumbnailLoaded() {
        guard isEnabled,
              firstMediaMilliseconds == nil
        else { return }
        start()
        guard let startedAtNanoseconds else { return }
        let uptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        let milliseconds = elapsedMilliseconds(
            since: startedAtNanoseconds,
            now: uptimeNanoseconds
        )
        firstMediaMilliseconds = milliseconds
        markStartupPhase(.firstMediaPosterDrawn)
        logger.info(
            "installed_first_media latency_ms=\(milliseconds, privacy: .public)"
        )
        print(
            "LOCALJOURNAL_INSTALLED_PERFORMANCE_FIRST_MEDIA_UPTIME_NS "
                + String(uptimeNanoseconds)
        )
        fflush(stdout)
        finishFirstMediaScenarioIfReady()
    }

    private func finishFirstMediaScenarioIfReady() {
        guard scenario == "first-media-thumbnail",
              !didReportFirstMedia,
              let firstFrameMilliseconds,
              let interactiveMilliseconds,
              let firstMediaMilliseconds
        else { return }
        didReportFirstMedia = true
        var payload: [String: Double] = [
            "firstFrameMs": firstFrameMilliseconds,
            "firstMediaMs": firstMediaMilliseconds,
            "interactiveMs": interactiveMilliseconds,
            "interactiveToFirstMediaMs": firstMediaMilliseconds - interactiveMilliseconds,
        ]
        if let residentSetMiB = InstalledProcessMetrics.currentResidentSetMiB() {
            payload["residentSetMiB"] = residentSetMiB
        }
        if let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys]
        ), let json = String(data: data, encoding: .utf8) {
            print("LOCALJOURNAL_INSTALLED_FIRST_MEDIA_PERFORMANCE_JSON \(json)")
            fflush(stdout)
        }
        if environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_AUTO_EXIT"] == "1" {
            DispatchQueue.main.async {
                fflush(stdout)
                exit(EXIT_SUCCESS)
            }
        }
    }

    private func elapsedMilliseconds(
        since startedAtNanoseconds: UInt64,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Double {
        let elapsed = now - startedAtNanoseconds
        return Double(elapsed) / 1_000_000
    }

    private func elapsedMillisecondsIfOrdered(
        since startedAtNanoseconds: UInt64,
        now: UInt64
    ) -> Double? {
        guard now >= startedAtNanoseconds else { return nil }
        return Double(now - startedAtNanoseconds) / 1_000_000
    }

    private static func currentProcessStartWallClockNanoseconds() -> UInt64? {
        #if canImport(Darwin)
        var processInfo = kinfo_proc()
        var processInfoSize = MemoryLayout<kinfo_proc>.size
        var managementInformationBase: [Int32] = [
            CTL_KERN,
            KERN_PROC,
            KERN_PROC_PID,
            getpid(),
        ]
        let result = sysctl(
            &managementInformationBase,
            u_int(managementInformationBase.count),
            &processInfo,
            &processInfoSize,
            nil,
            0
        )
        guard result == 0,
              processInfoSize == MemoryLayout<kinfo_proc>.size
        else { return nil }
        return wallClockNanoseconds(processInfo.kp_proc.p_starttime)
        #else
        return nil
        #endif
    }

    private static func currentWallClockNanoseconds() -> UInt64? {
        #if canImport(Darwin)
        var currentTime = timeval()
        guard gettimeofday(&currentTime, nil) == 0 else { return nil }
        return wallClockNanoseconds(currentTime)
        #else
        return nil
        #endif
    }

    private static func wallClockNanoseconds(_ time: timeval) -> UInt64? {
        guard time.tv_sec >= 0, time.tv_usec >= 0 else { return nil }
        let seconds = UInt64(time.tv_sec)
        let microseconds = UInt64(time.tv_usec)
        guard seconds <= UInt64.max / 1_000_000_000,
              microseconds < 1_000_000
        else { return nil }
        return seconds * 1_000_000_000 + microseconds * 1_000
    }

}

/// Opt-in, permission-free timeline scroll measurement for task-owned roots.
///
/// The app drives the real timeline's platform scroll view through direct
/// content-offset traversal while a display link observes main-run-loop frame
/// delivery. Payloads contain only aggregate timings, row counts, and
/// self-process memory; journal identifiers and paths never leave the view
/// closure.
@MainActor
final class InstalledScrollPerformanceProbe: NSObject {
    static let shared = InstalledScrollPerformanceProbe()
    private static let nominalRefreshRateHz = 60.0
    private static let nominalFrameIntervalSeconds = 1.0 / nominalRefreshRateHz

    private let environment = ProcessInfo.processInfo.environment
    private var displayLink: CADisplayLink?
    private var isRunning = false
    private var isCompleted = false
    private var lastTimestamp: CFTimeInterval?
    private var sampledFrameMilliseconds: [Double] = []
    private var expectedRefreshCount = 0
    private var missedRefreshCount = 0
    private var peakResidentSetMiB: Double = 0
    private var energyStartSnapshot: InstalledProcessEnergySnapshot?
    private var measuredDurationSeconds = 0.0
    private var scrollProgressHandler: (@MainActor (Double) -> Bool)?
    private var scrollStartedAt: CFTimeInterval?
    private var scrollControllerFailed = false
    private var measuredRowCount = 0
    #if os(macOS)
    private var macDisplayLinkScreen: NSScreen?
    #endif

    private var isEnabled: Bool {
        environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_PROBE"] == "1"
            && environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_SCENARIO"] == "timeline-scroll"
    }

    func runIfNeeded(
        rowCount: Int,
        setScrollProgress: @escaping @MainActor (Double) -> Bool
    ) async {
        guard isEnabled,
              !isRunning,
              !isCompleted,
              rowCount >= 20,
              setScrollProgress(0)
        else { return }

        isRunning = true
        // Let the loaded timeline settle at its first row before measuring the
        // continuous traversal. Startup/interactive latency has a separate
        // fail-closed gate and must not be double-counted as a scroll hitch.
        try? await Task.sleep(nanoseconds: 750_000_000)
        guard !Task.isCancelled else {
            isRunning = false
            return
        }
        guard setScrollProgress(0),
              startSampling(
                rowCount: rowCount,
                setScrollProgress: setScrollProgress
              )
        else {
            failAndExit("display-link-unavailable")
            return
        }

        // The display link completes the four 1.1-second legs itself. Keeping
        // the old main-actor sleep alive for an extra 250 ms measured a
        // stationary tail and let its wake-up contend with the final display
        // callback. That could manufacture a three-refresh "hitch" after the
        // actual traversal had already ended.
    }

    #if os(macOS)
    /// Binds frame accounting to the screen that actually owns the measured
    /// timeline. `NSScreen.main` follows keyboard focus and can point at a
    /// different-refresh-rate display while the isolated app runs elsewhere.
    func runIfNeeded(
        rowCount: Int,
        displayLinkScreen: NSScreen?,
        setScrollProgress: @escaping @MainActor (Double) -> Bool
    ) async {
        macDisplayLinkScreen = displayLinkScreen
        await runIfNeeded(
            rowCount: rowCount,
            setScrollProgress: setScrollProgress
        )
    }
    #endif

    private func completeSampling() {
        let rowCount = measuredRowCount
        let energyStart = energyStartSnapshot
        let energyEnd = InstalledProcessMetrics.energySnapshot()
        stopSampling()
        guard !scrollControllerFailed else {
            failAndExit("scroll-controller-failed")
            return
        }
        guard sampledFrameMilliseconds.count >= 60 else {
            failAndExit("insufficient-display-link-samples")
            return
        }
        guard expectedRefreshCount >= sampledFrameMilliseconds.count else {
            failAndExit("invalid-refresh-accounting")
            return
        }
        guard let maxFrameMilliseconds = sampledFrameMilliseconds.max() else {
            failAndExit("missing-frame-maximum")
            return
        }
        guard measuredDurationSeconds >= 4.4,
              let energyStart,
              let energyEnd,
              let energyDelta = energyEnd.delta(from: energyStart)
        else {
            failAndExit("invalid-task-power-accounting")
            return
        }

        let orderedFrames = sampledFrameMilliseconds.sorted()
        let p95Index = max(0, Int(ceil(Double(orderedFrames.count) * 0.95)) - 1)
        let p95FrameMilliseconds = orderedFrames[p95Index]
        let hitchRatePercent = expectedRefreshCount == 0
            ? 100
            : Double(missedRefreshCount) / Double(expectedRefreshCount) * 100
        let payload: [String: Any] = [
            "displayLinkSampleCount": sampledFrameMilliseconds.count,
            "expectedRefreshCount": expectedRefreshCount,
            "hitchRatePercent": hitchRatePercent,
            "maxFrameMs": maxFrameMilliseconds,
            "missedRefreshCount": missedRefreshCount,
            "nominalFrameIntervalMs": Self.nominalFrameIntervalSeconds * 1_000,
            "nominalRefreshRateHz": Self.nominalRefreshRateHz,
            "p95FrameMs": p95FrameMilliseconds,
            "peakResidentSetMiB": peakResidentSetMiB,
            "platformIdleWakeupCount": energyDelta.platformIdleWakeups,
            "rowCount": rowCount,
            "scrollCPUTimeMs": energyDelta.cpuTimeMilliseconds,
            "scrollDurationSeconds": measuredDurationSeconds,
            "scrollLegCount": 4,
            "taskEnergyDelta": energyDelta.taskEnergy,
            "taskInterruptWakeupCount": energyDelta.interruptWakeups,
            "timerWakeupCount": energyDelta.timerWakeups,
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(
                  withJSONObject: payload,
                  options: [.sortedKeys]
              ),
              let json = String(data: data, encoding: .utf8)
        else {
            failAndExit("invalid-scroll-payload")
            return
        }

        isRunning = false
        isCompleted = true
        print("LOCALJOURNAL_INSTALLED_SCROLL_PERFORMANCE_JSON \(json)")
        fflush(stdout)
        if environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_AUTO_EXIT"] == "1" {
            DispatchQueue.main.async {
                fflush(stdout)
                exit(EXIT_SUCCESS)
            }
        }
    }

    private func startSampling(
        rowCount: Int,
        setScrollProgress: @escaping @MainActor (Double) -> Bool
    ) -> Bool {
        sampledFrameMilliseconds.removeAll(keepingCapacity: true)
        expectedRefreshCount = 0
        missedRefreshCount = 0
        lastTimestamp = nil
        scrollStartedAt = nil
        scrollControllerFailed = false
        measuredRowCount = rowCount
        measuredDurationSeconds = 0
        scrollProgressHandler = setScrollProgress
        peakResidentSetMiB = InstalledProcessMetrics.peakResidentSetMiB()
            ?? InstalledProcessMetrics.currentResidentSetMiB()
            ?? 0
        guard let energySnapshot = InstalledProcessMetrics.energySnapshot()
        else { return false }
        energyStartSnapshot = energySnapshot

        #if os(macOS)
        guard let link = macDisplayLinkScreen?.displayLink(
            target: self,
            selector: #selector(displayLinkDidFire(_:))
        ) else { return false }
        #else
        let link = CADisplayLink(
            target: self,
            selector: #selector(displayLinkDidFire(_:))
        )
        #endif
        displayLink = link
        link.add(to: .main, forMode: .common)
        return true
    }

    private func stopSampling() {
        displayLink?.invalidate()
        displayLink = nil
        #if os(macOS)
        macDisplayLinkScreen = nil
        #endif
        scrollProgressHandler = nil
        scrollStartedAt = nil
        energyStartSnapshot = nil
        if let residentSetMiB = InstalledProcessMetrics.peakResidentSetMiB()
            ?? InstalledProcessMetrics.currentResidentSetMiB() {
            peakResidentSetMiB = max(peakResidentSetMiB, residentSetMiB)
        }
    }

    @objc
    private func displayLinkDidFire(_ link: CADisplayLink) {
        let traversalCompleted = driveScroll(at: link.timestamp)
        defer {
            lastTimestamp = link.timestamp
        }
        guard let lastTimestamp else {
            if traversalCompleted { completeSampling() }
            return
        }
        let interval = link.timestamp - lastTimestamp
        guard interval > 0 else {
            if traversalCompleted { completeSampling() }
            return
        }

        let frameMilliseconds = interval * 1_000
        sampledFrameMilliseconds.append(frameMilliseconds)
        // On macOS 27, CADisplayLink can deliver near 60 Hz while
        // targetTimestamp advertises another display's 120/144 Hz cadence.
        // The release budget was frozen at 60 Hz; count a miss only when the
        // delivered callback represents at least 1.5 nominal frames.
        let representedRefreshes = max(
            1,
            Int((interval / Self.nominalFrameIntervalSeconds).rounded())
        )
        expectedRefreshCount += representedRefreshes
        missedRefreshCount += max(0, representedRefreshes - 1)
        if traversalCompleted { completeSampling() }
    }

    private func driveScroll(at timestamp: CFTimeInterval) -> Bool {
        guard let scrollProgressHandler else { return false }
        guard let scrollStartedAt else {
            self.scrollStartedAt = timestamp
            if !scrollProgressHandler(0) {
                scrollControllerFailed = true
            }
            return false
        }
        let legDuration = 1.1
        let elapsed = max(0, timestamp - scrollStartedAt)
        let boundedElapsed = min(elapsed, legDuration * 4)
        let leg = min(3, Int(boundedElapsed / legDuration))
        let legProgress = min(1, (boundedElapsed - Double(leg) * legDuration) / legDuration)
        let progress = leg.isMultiple(of: 2) ? legProgress : 1 - legProgress
        if !scrollProgressHandler(progress) {
            scrollControllerFailed = true
        }
        measuredDurationSeconds = boundedElapsed
        return elapsed >= legDuration * 4
    }

    private func failAndExit(_ reason: String) {
        stopSampling()
        isRunning = false
        isCompleted = true
        fputs("LOCALJOURNAL_INSTALLED_SCROLL_PERFORMANCE_ERROR \(reason)\n", stderr)
        fflush(stderr)
        if environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_AUTO_EXIT"] == "1" {
            DispatchQueue.main.async {
                exit(EXIT_FAILURE)
            }
        }
    }
}

struct InstalledTimelineScrollResolver: View {
    var rowCount: Int

    var body: some View {
        #if os(macOS)
        InstalledMacTimelineScrollResolver(rowCount: rowCount)
        #else
        InstalledIOSTimelineScrollResolver(rowCount: rowCount)
        #endif
    }
}

#if os(macOS)
private struct InstalledMacTimelineScrollResolver: NSViewRepresentable {
    var rowCount: Int

    func makeNSView(context: Context) -> ResolverView {
        let view = ResolverView()
        view.rowCount = rowCount
        return view
    }

    func updateNSView(_ nsView: ResolverView, context: Context) {
        nsView.rowCount = rowCount
        nsView.resolveAfterLayout()
    }

    @MainActor
    final class ResolverView: NSView {
        var rowCount = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            resolveAfterLayout()
        }

        func resolveAfterLayout() {
            DispatchQueue.main.async { [weak self] in
                self?.resolveScrollView()
            }
            for delay in [0.5, 1.2] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.resolveScrollView()
                }
            }
        }

        private func resolveScrollView() {
            var ancestor = superview
            while let candidate = ancestor {
                if let scrollView = candidate as? NSScrollView {
                    runProbe(with: scrollView)
                    return
                }
                ancestor = candidate.superview
            }
            guard let window,
                  let contentView = window.contentView
            else { return }
            let resolverCenter = convert(
                NSPoint(x: bounds.midX, y: bounds.midY),
                to: nil
            )
            let candidates = visibleScrollViews(in: contentView).filter { scrollView in
                let frame = scrollView.convert(scrollView.bounds, to: nil)
                let scrollRange = (scrollView.documentView?.bounds.height ?? 0)
                    - scrollView.contentView.bounds.height
                return frame.contains(resolverCenter) && scrollRange > 1
            }
            if let scrollView = candidates.min(by: {
                $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height
            }) {
                runProbe(with: scrollView)
            }
        }

        private func visibleScrollViews(in root: NSView) -> [NSScrollView] {
            var results: [NSScrollView] = []
            if let scrollView = root as? NSScrollView,
               !scrollView.isHidden,
               scrollView.alphaValue > 0,
               scrollView.bounds.width > 80,
               scrollView.bounds.height > 80 {
                results.append(scrollView)
            }
            for child in root.subviews {
                results.append(contentsOf: visibleScrollViews(in: child))
            }
            return results
        }

        private func runProbe(with scrollView: NSScrollView) {
            let capturedRowCount = rowCount
            let displayLinkScreen = scrollView.window?.screen
            Task { @MainActor [weak scrollView] in
                guard let scrollView else { return }
                await InstalledScrollPerformanceProbe.shared.runIfNeeded(
                    rowCount: capturedRowCount,
                    displayLinkScreen: displayLinkScreen,
                    setScrollProgress: { progress in
                        guard let documentView = scrollView.documentView
                        else { return false }
                        let clipView = scrollView.contentView
                        let minimumY = documentView.bounds.minY
                        let scrollRange = max(
                            0,
                            documentView.bounds.height - clipView.bounds.height
                        )
                        guard scrollRange > 1 else { return false }
                        let boundedProgress = min(max(progress, 0), 1)
                        clipView.scroll(
                            to: NSPoint(
                                x: clipView.bounds.origin.x,
                                y: minimumY + scrollRange * CGFloat(boundedProgress)
                            )
                        )
                        return true
                    }
                )
            }
        }
    }
}
#elseif os(iOS)
private struct InstalledIOSTimelineScrollResolver: UIViewRepresentable {
    var rowCount: Int

    func makeUIView(context: Context) -> ResolverView {
        let view = ResolverView()
        view.rowCount = rowCount
        return view
    }

    func updateUIView(_ uiView: ResolverView, context: Context) {
        uiView.rowCount = rowCount
        uiView.resolveAfterLayout()
    }

    @MainActor
    final class ResolverView: UIView {
        var rowCount = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            resolveAfterLayout()
        }

        func resolveAfterLayout() {
            DispatchQueue.main.async { [weak self] in
                self?.resolveScrollView()
            }
            for delay in [0.5, 1.2] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.resolveScrollView()
                }
            }
        }

        private func resolveScrollView() {
            var ancestor = superview
            while let candidate = ancestor {
                if let scrollView = candidate as? UIScrollView {
                    runProbe(with: scrollView)
                    return
                }
                ancestor = candidate.superview
            }
            guard let window else { return }
            let resolverCenter = convert(
                CGPoint(x: bounds.midX, y: bounds.midY),
                to: window
            )
            let candidates = visibleScrollViews(in: window).filter { scrollView in
                let frame = scrollView.convert(scrollView.bounds, to: window)
                let minimumY = -scrollView.adjustedContentInset.top
                let maximumY = scrollView.contentSize.height
                    - scrollView.bounds.height
                    + scrollView.adjustedContentInset.bottom
                return frame.contains(resolverCenter) && maximumY - minimumY > 1
            }
            let resolverFrame = convert(bounds, to: window)
            if let scrollView = candidates.max(by: {
                overlapArea(of: $0, in: window, with: resolverFrame)
                    < overlapArea(of: $1, in: window, with: resolverFrame)
            }) {
                runProbe(with: scrollView)
            }
        }

        private func overlapArea(
            of scrollView: UIScrollView,
            in window: UIWindow,
            with resolverFrame: CGRect
        ) -> CGFloat {
            let scrollFrame = scrollView.convert(scrollView.bounds, to: window)
            let intersection = scrollFrame.intersection(resolverFrame)
            guard !intersection.isNull else { return 0 }
            return intersection.width * intersection.height
        }

        private func visibleScrollViews(in root: UIView) -> [UIScrollView] {
            var results: [UIScrollView] = []
            if let scrollView = root as? UIScrollView,
               !scrollView.isHidden,
               scrollView.alpha > 0,
               scrollView.bounds.width > 80,
               scrollView.bounds.height > 80 {
                results.append(scrollView)
            }
            for child in root.subviews {
                results.append(contentsOf: visibleScrollViews(in: child))
            }
            return results
        }

        private func runProbe(with scrollView: UIScrollView) {
            let capturedRowCount = rowCount
            Task { @MainActor [weak scrollView] in
                guard let scrollView else { return }
                await InstalledScrollPerformanceProbe.shared.runIfNeeded(
                    rowCount: capturedRowCount,
                    setScrollProgress: { progress in
                        let minimumY = -scrollView.adjustedContentInset.top
                        let maximumY = max(
                            minimumY,
                            scrollView.contentSize.height
                                - scrollView.bounds.height
                                + scrollView.adjustedContentInset.bottom
                        )
                        let scrollRange = maximumY - minimumY
                        guard scrollRange > 1 else { return false }
                        let boundedProgress = min(max(progress, 0), 1)
                        scrollView.setContentOffset(
                            CGPoint(
                                x: scrollView.contentOffset.x,
                                y: minimumY + scrollRange * CGFloat(boundedProgress)
                            ),
                            animated: false
                        )
                        return true
                    }
                )
            }
        }
    }
}
#endif

private struct InstalledProcessEnergySnapshot {
    var userTimeAbsoluteTicks: UInt64
    var systemTimeAbsoluteTicks: UInt64
    var interruptWakeups: UInt64
    var platformIdleWakeups: UInt64
    var timerWakeupsBin1: UInt64
    var timerWakeupsBin2: UInt64
    var taskEnergy: UInt64

    func delta(from earlier: Self) -> InstalledProcessEnergyDelta? {
        guard let user = Self.subtract(
                  userTimeAbsoluteTicks,
                  earlier.userTimeAbsoluteTicks
              ),
              let system = Self.subtract(
                  systemTimeAbsoluteTicks,
                  earlier.systemTimeAbsoluteTicks
              ),
              let interrupt = Self.subtract(
                  interruptWakeups,
                  earlier.interruptWakeups
              ),
              let idle = Self.subtract(
                  platformIdleWakeups,
                  earlier.platformIdleWakeups
              ),
              let timer1 = Self.subtract(
                  timerWakeupsBin1,
                  earlier.timerWakeupsBin1
              ),
              let timer2 = Self.subtract(
                  timerWakeupsBin2,
                  earlier.timerWakeupsBin2
              ),
              let energy = Self.subtract(taskEnergy, earlier.taskEnergy)
        else { return nil }
        let (cpuAbsoluteTicks, cpuOverflow) = user.addingReportingOverflow(system)
        let (timerWakeups, timerOverflow) = timer1.addingReportingOverflow(timer2)
        guard !cpuOverflow, !timerOverflow else { return nil }
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS,
              timebase.denom > 0 else { return nil }
        let cpuTimeMilliseconds = Double(cpuAbsoluteTicks)
            * Double(timebase.numer)
            / Double(timebase.denom)
            / 1_000_000
        guard cpuTimeMilliseconds.isFinite else { return nil }
        return InstalledProcessEnergyDelta(
            cpuTimeMilliseconds: cpuTimeMilliseconds,
            interruptWakeups: interrupt,
            platformIdleWakeups: idle,
            timerWakeups: timerWakeups,
            taskEnergy: energy
        )
    }

    private static func subtract(_ later: UInt64, _ earlier: UInt64) -> UInt64? {
        guard later >= earlier else { return nil }
        return later - earlier
    }
}

private struct InstalledProcessEnergyDelta {
    var cpuTimeMilliseconds: Double
    var interruptWakeups: UInt64
    var platformIdleWakeups: UInt64
    var timerWakeups: UInt64
    var taskEnergy: UInt64
}

private enum InstalledProcessMetrics {
    static func energySnapshot() -> InstalledProcessEnergySnapshot? {
        #if canImport(Darwin)
        var info = task_power_info_v2()
        var count = mach_msg_type_number_t(
            MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { infoPointer in
            infoPointer.withMemoryRebound(
                to: integer_t.self,
                capacity: Int(count)
            ) { integerPointer in
                task_info(
                    mach_task_self_,
                    task_flavor_t(TASK_POWER_INFO_V2),
                    integerPointer,
                    &count
                )
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        #if arch(arm64) || arch(arm)
        let cpu = info.cpu_energy
        return InstalledProcessEnergySnapshot(
            userTimeAbsoluteTicks: cpu.total_user,
            systemTimeAbsoluteTicks: cpu.total_system,
            interruptWakeups: cpu.task_interrupt_wakeups,
            platformIdleWakeups: cpu.task_platform_idle_wakeups,
            timerWakeupsBin1: cpu.task_timer_wakeups_bin_1,
            timerWakeupsBin2: cpu.task_timer_wakeups_bin_2,
            taskEnergy: info.task_energy
        )
        #else
        // Darwin only exposes task_energy on ARM. Keep the production app
        // buildable for Intel Macs without inventing a non-equivalent energy
        // value; the optional installed-performance probe is unavailable there.
        return nil
        #endif
        #else
        return nil
        #endif
    }

    static func peakResidentSetMiB() -> Double? {
        #if canImport(Darwin)
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0,
              usage.ru_maxrss >= 0
        else { return nil }
        return Double(usage.ru_maxrss) / 1_048_576
        #else
        return nil
        #endif
    }

    static func currentResidentSetMiB() -> Double? {
        #if canImport(Darwin)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { infoPointer in
            infoPointer.withMemoryRebound(
                to: integer_t.self,
                capacity: Int(count)
            ) { integerPointer in
                task_info(
                    mach_task_self_,
                    task_flavor_t(MACH_TASK_BASIC_INFO),
                    integerPointer,
                    &count
                )
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.resident_size) / 1_048_576
        #else
        return nil
        #endif
    }
}
