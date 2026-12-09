// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/Shared/AgentActivityAttributes.swift
//
// [Daypost] Upstream's Live Activity for running chats, cut to what Daypost
// shows: the app words every value (titles already hidden for locked chats),
// so the widget only lays it out. No audio control, loop counter or last
// message: the lock screen never shows what a chat said.
#if os(iOS)
import ActivityKit
import Foundation

struct AssistantActivityAttributes: ActivityAttributes {
    var startDate: Date

    struct Session: Codable, Hashable {
        var title: String
        /// SF Symbol for what the chat is doing.
        var icon: String
        var status: String
        var isCompleted: Bool
    }

    struct ContentState: Codable, Hashable {
        /// The Assistant's name from SOUL.md.
        var name: String
        var active: Int
        var sessions: [Session]
        /// The session on show; rotates with each update, as upstream's carousel.
        var index: Int
        var allCompleted: Bool
        var finishedAt: Date?

        var current: Session? { sessions.isEmpty ? nil : sessions[min(max(index, 0), sessions.count - 1)] }
    }
}
#endif
