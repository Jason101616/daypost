// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Based on upstream `Diagnostics/CrashReporter.swift`: the MetricKit subscriber that keeps the
// system's crash and hang diagnostics as files the user can read and export.
// Adapted for Daypost: MetricKit only (no signal handlers, launch markers,
// heartbeats or breadcrumbs); each payload with a crash or hang is written
// beside the Assistant's logs as `crash-<time>.log`. Nothing is sent anywhere.
import Foundation
import LocalJournalCore
import MetricKit

final class AssistantCrashReports: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = AssistantCrashReports()

    func start() {
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let crashes = payload.crashDiagnostics?.count ?? 0
            let hangs = payload.hangDiagnostics?.count ?? 0
            guard crashes + hangs > 0 else { continue }
            let json = payload.jsonRepresentation()
            let pretty = (try? JSONSerialization.jsonObject(with: json))
                .flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.prettyPrinted, .sortedKeys]) } ?? json
            let text = "MetricKit diagnostics: \(crashes) crash(es), \(hangs) hang(s), "
                + "\(payload.timeStampBegin) – \(payload.timeStampEnd)\n\n" + String(decoding: pretty, as: UTF8.self)
            AssistantLog.shared.writeCrash(text, at: payload.timeStampEnd)
            AssistantLog.shared.write("Diagnostics", "MetricKit: \(crashes) crash(es), \(hangs) hang(s) saved")
        }
    }
}
