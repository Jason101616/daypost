import Foundation
import Observation

/// The observable ownership boundary for UI-facing feature state. Each stored
/// feature is tracked independently by Observation, so a Media progress update
/// does not invalidate an Entries, Editor, Memories, or Settings reader.
@MainActor
@Observable
public final class JournalFeatureStateStore {
    public private(set) var editor: JournalEditorFeatureState
    public private(set) var entries: JournalEntriesFeatureState
    public private(set) var media: JournalMediaFeatureState
    public private(set) var memories: JournalMemoriesFeatureState
    public private(set) var settings: JournalSettingsFeatureState

    public init(
        editor: JournalEditorFeatureState,
        entries: JournalEntriesFeatureState = JournalEntriesFeatureState(),
        media: JournalMediaFeatureState = JournalMediaFeatureState(),
        memories: JournalMemoriesFeatureState,
        settings: JournalSettingsFeatureState = JournalSettingsFeatureState()
    ) {
        self.editor = editor
        self.entries = entries
        self.media = media
        self.memories = memories
        self.settings = settings
    }

    public func updateEditor(
        _ update: (inout JournalEditorFeatureState) -> Void
    ) {
        var next = editor
        update(&next)
        guard next != editor else { return }
        editor = next
    }

    public func updateEntries(
        _ update: (inout JournalEntriesFeatureState) -> Void
    ) {
        var next = entries
        update(&next)
        guard next != entries else { return }
        entries = next
    }

    public func updateMedia(
        _ update: (inout JournalMediaFeatureState) -> Void
    ) {
        var next = media
        update(&next)
        guard next != media else { return }
        media = next
    }

    public func updateMemories(
        _ update: (inout JournalMemoriesFeatureState) -> Void
    ) {
        var next = memories
        update(&next)
        guard next != memories else { return }
        memories = next
    }

    public func updateSettings(
        _ update: (inout JournalSettingsFeatureState) -> Void
    ) {
        var next = settings
        update(&next)
        guard next != settings else { return }
        settings = next
    }
}
