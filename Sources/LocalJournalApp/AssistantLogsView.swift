// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Based on upstream `Views/Settings/LogManagementView.swift` and `CrashDiagnosticsView.swift`:
// the Enable Logging switch, Log Files and Crash Reports sections with swipe
// to delete, a file's newest 2 MB in a monospaced reader, Delete All Logs with
// its total, and Export Diagnostics (a sanitised zip). Adapted for Daypost:
// SwiftUI only (iOS and macOS); the Assistant's own log rather than captured
// stderr; MetricKit reports land as crash reports; what is shared is always
// the sanitised text, never the raw file; no Config Changes tab (that audits
// upstream's `minis-config` shell command, which Daypost does not have), no
// breadcrumbs, verbose tier or iCloud sync log.
import LocalJournalCore
import SwiftUI

struct AssistantLogsView: View {
    @State private var enabled = AssistantLog.shared.isEnabled
    @State private var files: [AssistantLog.File] = []
    @State private var confirmDeleteAll = false
    @State private var exporting = false
    @State private var exportURL: URL?
    @State private var exportError: String?

    private var running: [AssistantLog.File] { files.filter { $0.kind == .running } }
    private var crashes: [AssistantLog.File] { files.filter { $0.kind == .crash } }
    private var total: Int64 { files.reduce(0) { $0 + $1.size } }

    var body: some View {
        Form {
            Section {
                Toggle("Enable Logging", isOn: $enabled)
                    .onChange(of: enabled) { _, on in
                        AssistantHub.shared.preferences.loggingEnabled = on
                        AssistantLog.shared.setEnabled(on)
                    }
                    .accessibilityIdentifier("assistant-logging")
            } footer: {
                Text("Keeps a daily log of what the assistant did on this device: requests, tools, timings and errors, never your messages. Kept for 15 days.")
            }

            Section("Log Files") {
                if running.isEmpty {
                    Text("No log files").foregroundStyle(.secondary)
                } else {
                    ForEach(running) { file in row(file, title: file.name) }
                        .onDelete { delete(running, at: $0) }
                }
            }

            if !crashes.isEmpty {
                Section("Crash Reports") {
                    ForEach(crashes) { file in row(file, title: "⚠️ \(file.name)") }
                        .onDelete { delete(crashes, at: $0) }
                }
            }

            Section {
                Button {
                    export()
                } label: {
                    HStack {
                        Label("Export Diagnostics", systemImage: "square.and.arrow.up")
                        Spacer()
                        if exporting { ProgressView() }
                    }
                }
                .disabled(exporting || files.isEmpty)
                .accessibilityIdentifier("assistant-logs-export")
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label(exportURL.lastPathComponent, systemImage: "doc.zipper")
                    }
                }
                if let exportError {
                    Text(exportError).foregroundStyle(.red).font(.footnote)
                }
            } footer: {
                Text("A zip of the crash reports and the last 2 MB of the newest log. Keys, tokens, URL parameters and e-mail addresses are removed first.")
            }

            if !files.isEmpty {
                Section {
                    Button(role: .destructive) {
                        confirmDeleteAll = true
                    } label: {
                        HStack {
                            Label("Delete All Logs", systemImage: "trash")
                            Spacer()
                            Text(Self.size(total)).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("Total log storage: \(Self.size(total))")
                }
            }
        }
        .navigationTitle("Logs")
        .onAppear(perform: load)
        .alert("Delete All Logs?", isPresented: $confirmDeleteAll) {
            Button("Delete All", role: .destructive) {
                AssistantLog.shared.deleteAll()
                exportURL = nil
                load()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will delete \(Self.size(total)) of log files. This action cannot be undone.")
        }
    }

    private func row(_ file: AssistantLog.File, title: String) -> some View {
        NavigationLink {
            AssistantLogDetailView(file: file)
        } label: {
            HStack {
                Text(title).lineLimit(1)
                Spacer()
                Text(Self.size(file.size)).foregroundStyle(.secondary)
            }
        }
    }

    private func load() {
        AssistantLog.shared.flush()
        files = AssistantLog.shared.files()
    }

    private func delete(_ list: [AssistantLog.File], at offsets: IndexSet) {
        for index in offsets { AssistantLog.shared.delete(list[index]) }
        load()
    }

    private func export() {
        exporting = true
        exportError = nil
        let files = files
        Task.detached(priority: .userInitiated) {
            let result = Result { try AssistantDiagnostics.exportZip(files: files) }
            await MainActor.run {
                exporting = false
                switch result {
                case .success(let url): exportURL = url
                case .failure(let error): exportError = error.localizedDescription
                }
            }
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct AssistantLogDetailView: View {
    let file: AssistantLog.File
    @State private var text: String?

    var body: some View {
        Group {
            if let text {
                ScrollView([.vertical, .horizontal]) {
                    Text(text.isEmpty ? " " : text)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(file.name)
        .toolbar {
            if let text {
                ToolbarItem {
                    ShareLink(item: Self.sanitized(text, file: file), preview: SharePreview(file.name))
                }
            }
        }
        .task {
            let file = file
            text = await Task.detached(priority: .userInitiated) { AssistantLog.shared.read(file) }.value
        }
    }

    /// What leaves the device is the sanitised text, as upstream's export.
    static func sanitized(_ text: String, file: AssistantLog.File) -> String {
        file.kind == .running ? LogRedaction.sanitizeLogForExport(text) : LogRedaction.sanitizeForExport(text)
    }
}

/// Upstream's `CrashDiagnostics.exportZip`, for Daypost's files.
enum AssistantDiagnostics {
    static func exportZip(files: [AssistantLog.File], now: Date = Date()) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("AssistantDiagnostics", isDirectory: true)
        try? FileManager.default.removeItem(at: base)
        let folder = base.appendingPathComponent("Daypost-diagnostics-\(stamp)", isDirectory: true)
        var sources: [CrashDiagnosticsExport.Source] = files.filter { $0.kind == .crash }.map { file in
            .init(kind: .metricKit, path: "crashes/\(file.name)") { try? String(contentsOf: file.url, encoding: .utf8) }
        }
        if let newest = files.filter({ $0.kind == .running }).max(by: { $0.date < $1.date }) {
            sources.append(.init(kind: .log, path: "logs/\(newest.name)") { CrashDiagnosticsExport.tail(of: newest.url) })
        }
        let info = Bundle.main.infoDictionary
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        let header = "Daypost diagnostics\nApp \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
            + "\nSystem \(system)\nExported \(stamp)"
        try CrashDiagnosticsExport.writeBundle(sources, into: folder, header: header)
        let zip = base.appendingPathComponent("\(folder.lastPathComponent).zip")
        try CrashDiagnosticsExport.zip(folder: folder, to: zip)
        return zip
    }
}
