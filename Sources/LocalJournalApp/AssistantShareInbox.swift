// Written for Daypost, after OpenMinis's ShareCoordinator
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): what the Share extension
// saved in the app group opens a new Assistant chat. Text and links go into the
// message, photos become its attachments, and other files are copied into the
// Assistant's files and @-mentioned. Upstream's rules: only a share less than
// five minutes old is taken, once, and the shared files are cleaned up after.
#if os(iOS)
import Foundation
import LocalJournalCore
import UIKit

@MainActor
enum AssistantShareInbox {
    static let url = "daypost://assistant/share"
    /// Upstream's checkForPendingShare staleness.
    static let maxAge: TimeInterval = 300

    /// Opens what was shared, if anything recent waits.
    static func deliver(model: JournalAppModel) {
        guard let share = SharedContainerStore.loadPendingShare() else { return }
        SharedContainerStore.clearPendingShare()
        defer { SharedContainerStore.cleanSharedFiles() }
        guard Date().timeIntervalSince(share.timestamp) < maxAge else { return }
        let hub = AssistantHub.shared
        guard hub.isAvailable else { return }

        var lines: [String] = []
        var images: [AssistantImage] = []
        var mentions: [String] = []
        for item in share.items {
            switch item.kind {
            case .inlineText:
                lines.append(item.value)
            case .attachment:
                guard let source = SharedContainerStore.sharedFileDirectory?.appendingPathComponent(item.value) else { continue }
                if item.value.hasPrefix("shared-image-"), images.count < 4,
                   let data = try? Data(contentsOf: source), let small = PhotoTools.downscale(data) {
                    images.append(AssistantImage(data: small))
                } else if let path = copyIntoFiles(source, workspace: hub.workspace) {
                    mentions.append("@\(path)")
                }
            }
        }
        let text = (lines + (mentions.isEmpty ? [] : [mentions.joined(separator: " ")])).joined(separator: "\n")
        guard !text.isEmpty || !images.isEmpty else { return }
        hub.openShared(text: text, images: images, model: model)
    }

    /// Shared/<name> in the Assistant's files; the path to mention.
    private static func copyIntoFiles(_ source: URL, workspace: AssistantWorkspace) -> String? {
        var name = source.lastPathComponent
        if name.hasPrefix("shared-"), let underscore = name.firstIndex(of: "_") { name = String(name[name.index(after: underscore)...]) }
        let folder = workspace.root.appendingPathComponent("Shared", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var target = folder.appendingPathComponent(name)
        var copy = 2
        while FileManager.default.fileExists(atPath: target.path) {
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            target = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(copy)" : "\(base) \(copy).\(ext)")
            copy += 1
        }
        guard (try? FileManager.default.copyItem(at: source, to: target)) != nil else { return nil }
        return "Shared/\(target.lastPathComponent)"
    }
}
#endif
